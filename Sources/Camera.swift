// The Mac's camera, only while the session is ON. Live mode keeps it running (green light on) and a
// fresh frame goes with each message; otherwise it opens briefly for one photo and closes again.
import AVFoundation
import AppKit
import CoreImage

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let q = DispatchQueue(label: "claudevoice.camera")
    private let ctx = CIContext()
    private let lock = NSLock()
    private var latest: CGImage?
    private var latestAt = Date.distantPast
    private var configured = false
    private(set) var running = false
    private var startedAt = Date()
    static let photosDir = home.appendingPathComponent("Pictures/Claude Voice")

    static var permitted: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    private func configure() throws {
        guard !configured else { return }
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified) ?? AVCaptureDevice.default(for: .video) else {
            throw NSError(domain: "ClaudeVoice", code: 2, userInfo: [NSLocalizedDescriptionKey: "No camera found"])
        }
        let input = try AVCaptureDeviceInput(device: dev)
        session.beginConfiguration()
        session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
        if session.canAddInput(input) { session.addInput(input) }
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: q)
        if session.canAddOutput(out) { session.addOutput(out) }
        session.commitConfiguration()
        configured = true
    }

    func start() throws {
        guard Camera.permitted else { throw NSError(domain: "ClaudeVoice", code: 3, userInfo: [NSLocalizedDescriptionKey: "Camera not allowed"]) }
        try configure()
        guard !running else { return }
        lock.withLock { latest = nil }
        session.startRunning()
        running = true
        startedAt = Date()
        log("camera on")
    }

    func stop() {
        guard running else { return }
        session.stopRunning()
        running = false
        lock.withLock { latest = nil }
        log("camera off")
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Only keep a frame every ~0.2 s; that's plenty for photos.
        guard Date().timeIntervalSince(latestAt) > 0.2, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return }
        lock.withLock { latest = cg; latestAt = Date() }
    }

    /// A current frame. If the camera isn't running, opens it, lets exposure settle, grabs one, closes it.
    /// Call off the main thread.
    func frame(keepRunning: Bool) -> CGImage? {
        let wasRunning = running
        if !wasRunning { do { try start() } catch { log("camera error: \(error.localizedDescription)"); return nil } }
        // The first frames after opening are dark: wait for exposure (~1 s), or a fresh frame if already on.
        let settle = max(0, 1.0 - Date().timeIntervalSince(startedAt))
        let ask = Date()
        let deadline = Date().addingTimeInterval(settle + 1.5)
        var img: CGImage?
        while Date() < deadline {
            let (l, at) = lock.withLock { (latest, latestAt) }
            if let l, Date().timeIntervalSince(startedAt) >= 1.0, at >= ask.addingTimeInterval(-0.25) { img = l; break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if !wasRunning && !keepRunning { DispatchQueue.main.async { self.stop() } }
        return img
    }

    static func jpeg(_ img: CGImage, longest: Int, quality: Double) -> Data? {
        let (w, h) = Eyes.fit(img.width, img.height, longest: longest)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.cgContext.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }

    /// Saves a full-size photo to ~/Pictures/Claude Voice and returns its path.
    static func save(_ img: CGImage) -> String? {
        try? FileManager.default.createDirectory(at: photosDir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = photosDir.appendingPathComponent("Photo \(f.string(from: Date())).jpg")
        guard let d = jpeg(img, longest: 4000, quality: 0.9), (try? d.write(to: url)) != nil else { return nil }
        log("photo saved: \(url.path)")
        return url.path
    }
}
