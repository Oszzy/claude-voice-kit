// Local speech-to-text: whisper.cpp's whisper-server on 127.0.0.1:8178 (small.en model).
import Foundation

struct Heard {
    var text: String
    var noSpeech: [Double] = []
    var logprob: [Double] = []
}

final class Whisper {
    static let base = "http://127.0.0.1:8178"
    static let model = home.appendingPathComponent("models/whisper/ggml-small.en.bin").path
    static let prompt = "Safari, WhatsApp, Gmail, Finder, Claude, Telegram. New tab, close tab, scroll down, off."

    private var proc: Process?
    private var stopTimer: DispatchWorkItem?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.timeoutIntervalForRequest = 15
        return URLSession(configuration: c)
    }()

    // MARK: server lifecycle

    func healthy(timeout: TimeInterval = 0.3) -> Bool {
        var req = URLRequest(url: URL(string: Whisper.base + "/health")!)
        req.timeoutInterval = timeout
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        session.dataTask(with: req) { d, _, _ in
            if let d, let s = String(data: d, encoding: .utf8), s.contains("\"ok\"") { ok = true }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.2)
        return ok
    }

    /// Makes sure the server runs. Call off the main thread; returns false after ~10 s.
    func ensure() -> Bool {
        stopTimer?.cancel(); stopTimer = nil
        if healthy() { return true }
        if proc == nil || proc?.isRunning == false {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/whisper-server")
            p.arguments = ["-m", Whisper.model, "--host", "127.0.0.1", "--port", "8178", "-t", "4"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run(); proc = p; log("whisper-server started (pid \(p.processIdentifier))") }
            catch { log("whisper-server failed to start: \(error)"); return false }
        }
        for _ in 0..<50 { if healthy() { return true }; Thread.sleep(forTimeInterval: 0.2) }
        return false
    }

    /// After a session ends, stop the server in 5 minutes, but only if we started it.
    func scheduleStop() {
        guard let p = proc, p.isRunning else { return }
        let w = DispatchWorkItem { [weak self] in
            if p.isRunning { p.terminate(); log("whisper-server stopped (idle)") }
            self?.proc = nil
        }
        stopTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: w)
    }

    func terminateNow() { if let p = proc, p.isRunning { p.terminate() }; proc = nil }

    // MARK: transcription

    /// Synchronous request; call off the main thread.
    func transcribe(_ samples: [Float]) -> Heard? {
        var req = URLRequest(url: URL(string: Whisper.base + "/inference")!)
        req.httpMethod = "POST"
        let boundary = "cv-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(Whisper.wav(samples))
        body.append("\r\n".data(using: .utf8)!)
        field("response_format", "verbose_json")
        field("temperature", "0")
        field("prompt", Whisper.prompt)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        var out: Heard?
        session.dataTask(with: req) { d, _, err in
            defer { sem.signal() }
            guard let d, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                if let err { log("whisper error: \(err.localizedDescription)") }
                return
            }
            var h = Heard(text: (o["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            for s in o["segments"] as? [[String: Any]] ?? [] {
                if let n = s["no_speech_prob"] as? Double { h.noSpeech.append(n) }
                if let l = s["avg_logprob"] as? Double { h.logprob.append(l) }
            }
            out = h
        }.resume()
        _ = sem.wait(timeout: .now() + 20)
        return out
    }

    /// Returns a reason to drop the utterance, or nil to keep it.
    static func dropReason(_ h: Heard, awaitingAnswer: Bool) -> String? {
        var t = h.text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = t.last, ".!?,…".contains(last) { t.removeLast() }
        let low = t.lowercased()
        if low.isEmpty { return "empty" }
        if low == "okay" && awaitingAnswer { return nil }
        let junk = #"^(\[.*\]|\(.*\)|♪.*|\*.*\*|you|thank you|thanks|thanks for watching.*|bye|okay|\.+)$"#
        if low.range(of: junk, options: .regularExpression) != nil { return "filler/hallucination" }
        if t == Whisper.prompt || Whisper.prompt.lowercased().hasPrefix(low) && low.count > 12 { return "echoed prompt" }
        if !h.noSpeech.isEmpty, zip(h.noSpeech, h.logprob).allSatisfy({ $0.0 > 0.6 && $0.1 < -1.0 }) { return "no speech" }
        if !h.logprob.isEmpty, h.logprob.reduce(0, +) / Double(h.logprob.count) < -1.4 { return "low confidence" }
        return nil
    }

    /// 16 kHz mono PCM16 WAV, built in memory.
    static func wav(_ s: [Float]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(s.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes)
        d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        var pcm = [Int16](repeating: 0, count: s.count)
        for i in 0..<s.count { pcm[i] = Int16(max(-1, min(1, s[i])) * 32767) }
        pcm.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }
}
