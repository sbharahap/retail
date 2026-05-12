// ViewModels/CheckoutViewModel.swift
// ViewModel utama — kamera trolley + inference + tracker + barcode cart.
//
// Alur:
//   1. User scan barcode → CartItem ditambahkan
//   2. Binding window 3 detik terbuka → track baru yang muncul diikat ke CartItem
//   3. Tracker monitor semua track:
//      a. Track bound hilang → tunggu 10 detik (grace period) → takeout detected
//      b. Track unbound stabil → UnboundItem → foto + notifikasi

@preconcurrency import AVFoundation
import Combine
import CoreGraphics
import CoreImage
import SwiftUI

@MainActor
final class CheckoutViewModel: NSObject, ObservableObject {

    // ── Published state ───────────────────────────────────────────────────────
    @Published var tracks:        [TrackedObject] = []
    @Published var cartItems:     [CartItem]      = []
    @Published var unboundItems:  [UnboundItem]   = []   // produk belum di-scan
    @Published var total:         Int             = 0
    @Published var bannerMsg:     String          = ""
    @Published var bannerIsOK:    Bool            = true
    @Published var fps:           Double          = 0
    @Published var zone:          CGRect          = .zero
    @Published var previewLayer:  AVCaptureVideoPreviewLayer?

    // Barcode scanner sheet
    @Published var showBarcodeScanner: Bool = false

    // ── Private components ────────────────────────────────────────────────────
    nonisolated(unsafe) private let session: AVCaptureSession
    private let captureDelegate: CheckoutCaptureDelegate
    private let store           = ProductStore.shared
    private var bannerTask:     Task<Void, Never>?
    private let sessionQueue    = DispatchQueue(label: "com.szc.camera.session",
                                                qos: .userInitiated)
    private var isSessionConfigured = false
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObserver: NSKeyValueObservation?
    private var captureRotationObserver: NSKeyValueObservation?

    // FPS
    private var frameCount:   Int  = 0
    private var fpsTimestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    // Inference queue
    private let inferenceQueue = DispatchQueue(label: "com.szc.inference",
                                               qos: .userInteractive)

    // ── Binding window state ──────────────────────────────────────────────────
    /// CartItem yang sedang menunggu binding (baru di-scan).
    /// key = CartItem.id, value = deadline binding
    private var pendingBindings: [UUID: Date] = [:]

    // ── Unbound track frame counter ───────────────────────────────────────────
    /// Hitung berapa frame suatu track tidak ter-bind.
    /// Jika sudah melebihi threshold → foto + notifikasi.
    private var unboundFrameCount: [UUID: Int] = [:]

    // ── Takeout grace period (time-based) ─────────────────────────────────────
    /// Waktu pertama kali track bound mulai hilang dari kamera.
    /// Jika track terlihat lagi sebelum grace period habis → reset.
    /// Jika grace period habis → konfirmasi takeout.
    private var missingBoundSince: [UUID: Date] = [:]

    // ── Latest pixel buffer untuk foto unbound item ───────────────────────────
    private var latestPixelBuffer: CVPixelBuffer?

    // ── Init ──────────────────────────────────────────────────────────────────
    override init() {
        session         = AVCaptureSession()
        captureDelegate = CheckoutCaptureDelegate()
        super.init()

        captureDelegate.onFrameProcessed = { [weak self] tracks, visibleTracks, pixelBuffer in
            guard let self else { return }
            self.latestPixelBuffer = pixelBuffer
            // visibleTracks: sudah melewati hitCount guard → tidak flicker di UI
            self.tracks            = visibleTracks
            // Semua tracks (termasuk yang baru lahir) tetap dipakai untuk logic
            // internal (binding, takeout) agar tidak ada track yang ketinggalan.
            self.processTracks(tracks, pixelBuffer: pixelBuffer)
            self.updateFPS()
        }
        computeZone()
    }

    // ── Zone ──────────────────────────────────────────────────────────────
    // Konteks trolley: iPad di pegangan trolley, kamera belakang menghadap ke isi
    // trolley. Seluruh frame kamera = area trolley. Tidak perlu zona parsial.
    // Zone = full frame (0,0,1,1) agar semua produk yang terlihat kamera dianggap
    // berada di dalam keranjang.
    private func computeZone() {
        let z = CGRect(x: 0, y: 0, width: 1, height: 1)  // full frame = seluruh trolley
        zone                  = z
        captureDelegate.zone  = z
    }

    // ─────────────────────────────────────────────────────────────────────────
    // MARK: - Barcode scan handler
    // ─────────────────────────────────────────────────────────────────────────

    /// Dipanggil oleh BarcodeScannerView saat barcode berhasil di-scan.
    func handleBarcodeScan(_ result: BarcodeResult) {
        let barcode = result.value

        // Lookup produk dari ProductStore (barcode atau label)
        let label: String
        let price:  Int?

        if let product = store.userProducts.first(where: { $0.barcode == barcode }) {
            label = product.label
            price = product.price
        } else if let mapped = store.productForBarcode(barcode) {
            // Barcode dikenal dari built-in map → pakai nama & harga
            label = mapped.label
            price = mapped.price
        } else if let p = store.price(for: barcode) {
            // Barcode cocok langsung dengan label di price list
            label = barcode
            price = p
        } else {
            // Produk tidak dikenal
            label = barcode
            price = nil
        }

        // ── Kasus 1: item pernah ada tapi sudah ter-delist → kembalikan ke cart ──
        if let idx = cartItems.firstIndex(where: { $0.barcode == barcode && $0.isTakenOut }) {
            cartItems[idx].isTakenOut = false

            // Langsung bind ke track visible yang belum ter-bind.
            // TIDAK pakai batasan hitCount — produk sudah dikonfirmasi via scan ulang,
            // jadi track lama (hitCount tinggi) tetap valid untuk di-bind.
            let alreadyBoundIDs = Set(cartItems.compactMap { $0.boundTrackID })
            if let matchTrack = tracks.first(where: {
                !alreadyBoundIDs.contains($0.id) && $0.missingFrames <= 2
            }) {
                cartItems[idx].boundTrackID = matchTrack.id
                // Bersihkan entry missingBoundSince untuk track baru ini
                missingBoundSince[matchTrack.id] = nil
                print("🔗 [Restore] \(label) langsung bound ke track \(matchTrack.id)")
            } else {
                // Tidak ada track di frame sekarang → buka binding window
                cartItems[idx].boundTrackID = nil
                openBindingWindow(for: cartItems[idx].id)
                print("🔗 [Restore] \(label) — tidak ada track, buka binding window")
            }

            rebuildTotal()
            showBanner("↩️ \(label) dikembalikan ke keranjang", ok: true)
            return
        }

        // ── Kasus 2: item masih aktif → tambah quantity ───────────────────────
        if let idx = cartItems.firstIndex(where: { $0.barcode == barcode && !$0.isTakenOut }) {
            cartItems[idx].quantity += 1
            openBindingWindow(for: cartItems[idx].id)
            rebuildTotal()
            showBanner("✅ +1 \(label)", ok: true)
            return
        }

        // Item baru
        let newItem = CartItem(
            id:      UUID(),
            barcode: barcode,
            label:   label,
            price:   price
        )
        cartItems.append(newItem)
        openBindingWindow(for: newItem.id)
        rebuildTotal()
        showBanner("✅ \(label) ditambahkan", ok: true)
    }

    // ── Binding window ────────────────────────────────────────────────────────
    private func openBindingWindow(for cartItemID: UUID) {
        let deadline = Date().addingTimeInterval(ModelConfig.bindingWindowSeconds)
        pendingBindings[cartItemID] = deadline
    }

    // ─────────────────────────────────────────────────────────────────────────
    // MARK: - Per-frame track processing
    // ─────────────────────────────────────────────────────────────────────────

    private func processTracks(_ tracks: [TrackedObject],
                                pixelBuffer: CVPixelBuffer?) {
        let now = Date()

        // 1. Selalu coba bind track ke CartItem yang pending
        tryBindNewTracks(tracks, now: now)

        // 2. Auto-delisting: HANYA aktif jika enableAutoTakeout = true.
        //    Default = false karena model sering kehilangan track (false takeout).
        //    Prinsip: Cart = source of truth dari barcode scan, bukan dari tracker.
        if ModelConfig.enableAutoTakeout {
            detectTakeout(tracks, now: now)
        }

        // 3. Unbound detection: HANYA aktif jika enableUnboundDetection = true.
        //    Default = false karena model menghasilkan false positive (sub-region
        //    produk yang sudah di-scan dianggap produk baru yang belum di-scan).
        if ModelConfig.enableUnboundDetection {
            detectUnboundItems(tracks, pixelBuffer: pixelBuffer)
        }

        rebuildTotal()
    }

    // ── 1. Binding ────────────────────────────────────────────────────────────
    private func tryBindNewTracks(_ tracks: [TrackedObject], now: Date) {
        // Hapus binding window yang sudah expired
        pendingBindings = pendingBindings.filter { $0.value > now }
        guard !pendingBindings.isEmpty else { return }

        // Track baru = belum ter-bind, hitCount rendah (baru muncul), dan
        // TIDAK sedang dalam grace period (belum pernah hilang / timeout).
        // Track yang sedang "hilang" (ada di missingBoundSince) jangan di-bind
        // ke CartItem baru karena bisa jadi milik CartItem lama yang sedang loading.
        let tracksInGracePeriod = Set(missingBoundSince.keys)
        let newTracks = tracks.filter {
            !$0.isBound
            && $0.hitCount <= ModelConfig.bindingMaxHitCount
            && !tracksInGracePeriod.contains($0.id)
        }
        guard !newTracks.isEmpty else { return }

        // Untuk setiap CartItem yang pending, cari track terbaru yang unbound
        for (cartItemID, _) in pendingBindings {
            guard let cartIdx = cartItems.firstIndex(where: { $0.id == cartItemID }),
                  !cartItems[cartIdx].isBound
            else { continue }

            // Ambil track yang belum diikat ke item manapun
            let alreadyBoundTrackIDs = Set(cartItems.compactMap { $0.boundTrackID })
            let candidates = newTracks.filter {
                !alreadyBoundTrackIDs.contains($0.id)
            }
            guard let candidate = candidates.first else { continue }

            // Ikat
            cartItems[cartIdx].boundTrackID = candidate.id
            pendingBindings.removeValue(forKey: cartItemID)

            print("🔗 [Binding] \(cartItems[cartIdx].label) ↔ Track \(candidate.id)")
        }
    }

    // ── 2. Takeout detection (TIME-BASED — grace period 10 detik) ─────────────
    private func detectTakeout(_ tracks: [TrackedObject], now: Date) {
        let activeTrackIDs = Set(tracks.filter { $0.missingFrames == 0 }.map { $0.id })

        for idx in cartItems.indices {
            guard let boundID = cartItems[idx].boundTrackID,
                  !cartItems[idx].isTakenOut
            else { continue }

            if !activeTrackIDs.contains(boundID) {
                // Track sedang tidak terlihat
                if missingBoundSince[boundID] == nil {
                    // Pertama kali hilang → catat waktu mulai
                    missingBoundSince[boundID] = now
                    print("⏳ [Takeout] Track \(boundID) untuk \(cartItems[idx].label) mulai hilang...")
                }

                // Cek apakah grace period sudah habis
                if let missingStart = missingBoundSince[boundID],
                   now.timeIntervalSince(missingStart) >= ModelConfig.takeoutGracePeriod {
                    // Konfirmasi takeout — sudah 10 detik hilang
                    cartItems[idx].isTakenOut    = true
                    cartItems[idx].boundTrackID  = nil
                    missingBoundSince[boundID]   = nil
                    let label = cartItems[idx].label
                    showBanner("🛒 \(label) dikeluarkan dari keranjang", ok: false)
                    print("📤 [Takeout] \(label) dikonfirmasi takeout setelah \(ModelConfig.takeoutGracePeriod)s")
                }
            } else {
                // Track terlihat lagi → reset grace period
                if missingBoundSince[boundID] != nil {
                    print("✅ [Takeout] Track \(boundID) untuk \(cartItems[idx].label) kembali terlihat — reset timer")
                }
                missingBoundSince[boundID] = nil
            }
        }
    }

    // ── 3. Unbound item detection ─────────────────────────────────────────────
    private func detectUnboundItems(_ tracks: [TrackedObject],
                                     pixelBuffer: CVPixelBuffer?) {
        let boundTrackIDs    = Set(cartItems.compactMap { $0.boundTrackID })
        let resolvedTrackIDs = Set(unboundItems.filter { $0.isResolved }.map { $0.trackID })
        let existingUnbound  = Set(unboundItems.map { $0.trackID })

        for track in tracks where !boundTrackIDs.contains(track.id)
                                && !resolvedTrackIDs.contains(track.id)
                                && track.missingFrames == 0
                                && track.hitCount > ModelConfig.bindingMaxHitCount {

            // Increment counter untuk track ini
            unboundFrameCount[track.id, default: 0] += 1

            // Sudah stabil cukup lama → foto dan notifikasi
            if unboundFrameCount[track.id, default: 0] == ModelConfig.unboundStableFrameThreshold
                && !existingUnbound.contains(track.id) {

                let photo = captureSnapshot(pixelBuffer: pixelBuffer,
                                            bbox: track.boundingBox)
                let item  = UnboundItem(trackID: track.id, photoData: photo)
                unboundItems.append(item)
                showBanner("⚠️ Ada produk yang belum di-scan!", ok: false)
                print("📷 [Unbound] Track \(track.id) belum ter-bind, foto diambil")
            }
        }

        // Reset counter untuk track yang sudah tidak ada
        let activeIDs = Set(tracks.map { $0.id })
        unboundFrameCount = unboundFrameCount.filter { activeIDs.contains($0.key) }
    }

    // ── Ambil snapshot frame untuk unbound item ───────────────────────────────
    private func captureSnapshot(pixelBuffer: CVPixelBuffer?,
                                  bbox: CGRect) -> Data? {
        guard let pb = pixelBuffer else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pb)
        let ctx     = CIContext()
        guard let cgImage = ctx.createCGImage(ciImage, from: ciImage.extent)
        else { return nil }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.7)
    }

    // ── Mark unbound item sebagai resolved ────────────────────────────────────
    func resolveUnboundItem(id: UUID) {
        if let idx = unboundItems.firstIndex(where: { $0.id == id }) {
            unboundItems[idx].isResolved = true
            unboundFrameCount[unboundItems[idx].trackID] = 0
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    // MARK: - Cart actions
    // ─────────────────────────────────────────────────────────────────────────

    func removeCartItem(id: UUID) {
        if let idx = cartItems.firstIndex(where: { $0.id == id }) {
            let label = cartItems[idx].label
            if let trackID = cartItems[idx].boundTrackID {
                missingBoundSince[trackID] = nil
                unboundFrameCount[trackID] = 0
            }
            cartItems.remove(at: idx)
            rebuildTotal()
            showBanner("🗑 \(label) dihapus", ok: false)
        }
    }

    func resetCart() {
        cartItems        = []
        unboundItems     = []
        tracks           = []
        total            = 0
        pendingBindings  = [:]
        unboundFrameCount = [:]
        missingBoundSince = [:]
        showBanner("Keranjang direset 🔄", ok: false)
    }

    func saveReceipt() -> URL? {
        let activeItems = cartItems.filter { !$0.isTakenOut }
        guard !activeItems.isEmpty else {
            showBanner("Keranjang masih kosong!", ok: false)
            return nil
        }
        let lines = buildReceiptText(items: activeItems)
        let dir   = FileManager.default
                      .urls(for: .documentDirectory, in: .userDomainMask)[0]
                      .appendingPathComponent("Receipts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                  withIntermediateDirectories: true)
        let ts  = ISO8601DateFormatter().string(from: Date())
                    .replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent("receipt_\(ts).txt")
        try? lines.write(to: url, atomically: true, encoding: .utf8)
        showBanner("✅ Struk disimpan", ok: true)
        return url
    }

    private func rebuildTotal() {
        total = cartItems
            .filter { !$0.isTakenOut }
            .compactMap { $0.subtotal }
            .reduce(0, +)
    }

    private func buildReceiptText(items: [CartItem]) -> String {
        var lines = [
            String(repeating: "═", count: 42),
            "       SMART ZONE CHECKOUT",
            String(repeating: "═", count: 42),
            "  Waktu : \(Date().formatted(date: .numeric, time: .shortened))",
            String(repeating: "─", count: 42),
            "  Item                    Qty    Total",
            String(repeating: "─", count: 42),
        ]
        for item in items {
            let name = String(item.label.prefix(20))
                .padding(toLength: 20, withPad: " ", startingAt: 0)
            lines.append("  \(name) \(item.quantity)   \(item.displaySubtotal)")
        }
        lines += [
            String(repeating: "─", count: 42),
            "  TOTAL                        Rp \(total.formatted())",
            String(repeating: "═", count: 42),
            "         Terima kasih!",
            String(repeating: "═", count: 42),
        ]
        return lines.joined(separator: "\n")
    }

    // ─────────────────────────────────────────────────────────────────────────
    // MARK: - Camera setup (sama persis dengan sebelumnya)
    // ─────────────────────────────────────────────────────────────────────────

    private func setupCamera() {
        guard !isSessionConfigured else { return }
        session.sessionPreset = .hd1280x720
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        guard let device = AVCaptureDevice.default(
                .builtInWideAngleCamera, for: .video, position: .back),
              let input  = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input)
        else { showBanner("❌ Kamera tidak tersedia", ok: false); return }

        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.setSampleBufferDelegate(captureDelegate, queue: inferenceQueue)
        output.alwaysDiscardsLateVideoFrames = true

        guard session.canAddOutput(output) else {
            showBanner("❌ Output kamera error", ok: false); return
        }
        session.addOutput(output)

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspect
        configureRotation(device: device, output: output, previewLayer: layer)
        previewLayer      = layer
        isSessionConfigured = true
    }

    private func configureRotation(device: AVCaptureDevice,
                                    output: AVCaptureVideoDataOutput,
                                    previewLayer: AVCaptureVideoPreviewLayer) {
        if #available(iOS 17.0, *) {
            let coordinator = AVCaptureDevice.RotationCoordinator(
                device: device, previewLayer: previewLayer)
            rotationCoordinator = coordinator
            applyPreviewRotation(from: coordinator, to: previewLayer)
            applyCaptureRotation(from: coordinator, to: output)
            previewRotationObserver = coordinator.observe(
                \.videoRotationAngleForHorizonLevelPreview,
                options: [.initial, .new]
            ) { [weak self] c, _ in
                Task { @MainActor [weak self] in
                    guard let self, let l = self.previewLayer else { return }
                    self.applyPreviewRotation(from: c, to: l)
                }
            }
            captureRotationObserver = coordinator.observe(
                \.videoRotationAngleForHorizonLevelCapture,
                options: [.initial, .new]
            ) { [weak self, weak output] c, _ in
                guard let output else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.applyCaptureRotation(from: c, to: output)
                }
            }
        } else {
            output.connection(with: .video)?.videoOrientation      = .landscapeLeft
            previewLayer.connection?.videoOrientation               = .landscapeLeft
        }
    }

    private func applyPreviewRotation(from c: AVCaptureDevice.RotationCoordinator,
                                       to l: AVCaptureVideoPreviewLayer) {
        guard let conn = l.connection else { return }
        let angle = c.videoRotationAngleForHorizonLevelPreview
        guard conn.isVideoRotationAngleSupported(angle) else { return }
        conn.videoRotationAngle = angle
    }

    private func applyCaptureRotation(from c: AVCaptureDevice.RotationCoordinator,
                                       to o: AVCaptureVideoDataOutput) {
        guard let conn = o.connection(with: .video) else { return }
        let angle = c.videoRotationAngleForHorizonLevelCapture
        guard conn.isVideoRotationAngleSupported(angle) else { return }
        conn.videoRotationAngle = angle
    }

    func startSession() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:         startAuthorizedSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    if granted { self?.startAuthorizedSession() }
                    else { self?.showBanner("❌ Izin kamera ditolak", ok: false) }
                }
            }
        default: showBanner("❌ Izin kamera belum tersedia", ok: false)
        }
    }

    private func startAuthorizedSession() {
        if !isSessionConfigured { setupCamera() }
        guard isSessionConfigured else { return }
        sessionQueue.async { [session] in
            guard !session.isRunning else { return }
            session.startRunning()
        }
    }

    func stopSession() {
        sessionQueue.async { [session] in
            guard session.isRunning else { return }
            session.stopRunning()
        }
    }

    // ── Banner ────────────────────────────────────────────────────────────────
    func showBanner(_ msg: String, ok: Bool = true) {
        bannerMsg  = msg
        bannerIsOK = ok
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            self?.bannerMsg = ""
        }
    }

    // ── FPS ───────────────────────────────────────────────────────────────────
    private func updateFPS() {
        frameCount += 1
        let now     = CFAbsoluteTimeGetCurrent()
        let elapsed = now - fpsTimestamp
        if elapsed >= 1.0 {
            fps          = Double(frameCount) / elapsed
            frameCount   = 0
            fpsTimestamp = now
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Capture Delegate
// ─────────────────────────────────────────────────────────────────────────────

private final class CheckoutCaptureDelegate: NSObject,
                                              AVCaptureVideoDataOutputSampleBufferDelegate {
    let inference = InferenceEngine()
    let tracker   = DeepSortTracker()
    var zone: CGRect = .zero

    /// Callback: (allTracks, visibleTracks, pixelBuffer)
    /// - allTracks: semua track aktif (untuk logic binding/takeout)
    /// - visibleTracks: track yang sudah stabil (hitCount ≥ threshold, untuk UI)
    var onFrameProcessed: (@MainActor ([TrackedObject], [TrackedObject], CVPixelBuffer?) -> Void)?

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        // iPad landscape → sensor orientation = .right
        // Kirim orientation yang benar agar bounding box tidak terbalik/rotasi
        let detections = inference.detect(pixelBuffer: pixelBuffer, orientation: .right)
        tracker.update(detections: detections, pixelBuffer: pixelBuffer, zone: zone)

        let allTracks     = tracker.tracks
        let visibleTracks = tracker.visibleTracks
        Task { @MainActor [onFrameProcessed] in
            onFrameProcessed?(allTracks, visibleTracks, pixelBuffer)
        }
    }
}
