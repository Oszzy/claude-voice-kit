// Screenshots on demand (ScreenCaptureKit), kept in memory, our own panel left out, longest side 1280 px.
import AppKit
import ScreenCaptureKit

struct Shot {
    var origin: CGPoint      // display's top-left in global points (Quartz coordinates)
    var scale: Double        // image pixels per point
    var width = 0, height = 0, index = 1
    var base64 = ""
}

final class Eyes {
    var last: Shot?

    /// Maps a pixel in the last screenshot to a global screen point.
    static func toGlobal(x: Double, y: Double, shot: Shot) -> CGPoint {
        CGPoint(x: shot.origin.x + x / shot.scale, y: shot.origin.y + y / shot.scale)
    }

    static func fit(_ w: Int, _ h: Int, longest: Int = 1280) -> (Int, Int) {
        let m = max(w, h)
        guard m > longest else { return (w, h) }
        let k = Double(longest) / Double(m)
        return (Int((Double(w) * k).rounded()), Int((Double(h) * k).rounded()))
    }

    func capture(windowFrame: CGRect?) -> Shot? {
        let sem = DispatchSemaphore(value: 0)
        var result: Shot?
        Task.detached {
            defer { sem.signal() }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let centre = windowFrame.map { CGPoint(x: $0.midX, y: $0.midY) }
                let displays = content.displays
                guard !displays.isEmpty else { return }
                let idx = centre.flatMap { c in displays.firstIndex { CGDisplayBounds($0.displayID).contains(c) } }
                    ?? displays.firstIndex { $0.displayID == CGMainDisplayID() } ?? 0
                let d = displays[idx]
                let own = content.applications.filter { $0.processID == getpid() }
                let filter = SCContentFilter(display: d, excludingApplications: own, exceptingWindows: [])
                let cfg = SCStreamConfiguration()
                let (w, h) = Eyes.fit(d.width, d.height)
                cfg.width = w; cfg.height = h
                cfg.showsCursor = true
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                let rep = NSBitmapImageRep(cgImage: img)
                guard let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6]) else { return }
                let b = CGDisplayBounds(d.displayID)
                result = Shot(origin: b.origin, scale: Double(img.width) / Double(b.width), width: img.width, height: img.height,
                              index: idx + 1, base64: jpg.base64EncodedString())
            } catch {
                log("screenshot error: \(error.localizedDescription)")
            }
        }
        _ = sem.wait(timeout: .now() + 5)
        if var r = result { last = r; r.base64 = ""; log("screenshot \(r.width)x\(r.height) display \(r.index)") }
        return result
    }
}
