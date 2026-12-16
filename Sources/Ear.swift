// Continuous listening while the session is ON: mic → 16 kHz frames → voice activity detection →
// Whisper. Starts transcribing early (350 ms of quiet) so the result is ready at the 700 ms endpoint.
import AVFoundation

final class VAD {
    // 20 ms frames of 320 samples at 16 kHz.
    var endSilence = 35       // 700 ms of quiet ends an utterance
    var specSilence = 18      // 350 ms: transcribe early
    var preroll = 15          // 300 ms kept from before speech starts
    var minLoud = 8           // under 160 ms of loud audio is dropped (a lone "off" is ~220 ms)
    var maxFrames = 1500      // force an endpoint at 30 s
    var liveEvery = 50        // live transcript every 1 s

    private(set) var noiseFloor: Float = 0.005
    private(set) var speaking = false
    private var ring: [[Float]] = []
    private var recent: [Bool] = []
    private(set) var clip: [Float] = []
    private var frames = 0, loud = 0, quiet = 0, sinceLive = 0
    private var specSent = false

    var onStart: (() -> Void)?
    var onLive: (([Float]) -> Void)?
    var onSpeculative: (([Float]) -> Void)?
    var onResume: (() -> Void)?
    var onEndpoint: (([Float], Bool) -> Void)?   // clip, long enough to keep

    static func rms(_ f: [Float]) -> Float {
        var s: Float = 0; for x in f { s += x * x }; return sqrt(s / Float(max(f.count, 1)))
    }

    func reset() { speaking = false; ring = []; recent = []; clip = []; frames = 0; loud = 0; quiet = 0; specSent = false }

    func feed(_ f: [Float]) {
        let r = VAD.rms(f)
        let isLoud = r > max(0.012, noiseFloor * 3.0)
        recent.append(isLoud); if recent.count > 5 { recent.removeFirst() }
        if !speaking {
            if !isLoud { noiseFloor = noiseFloor * 0.98 + r * 0.02 }
            ring.append(f); if ring.count > preroll { ring.removeFirst() }
            if recent.filter({ $0 }).count >= 4 {
                speaking = true
                clip = ring.flatMap { $0 }; ring = []
                frames = clip.count / 320; loud = 4; quiet = 0; sinceLive = 0; specSent = false
                onStart?()
            }
            return
        }
        clip += f; frames += 1; sinceLive += 1
        if isLoud {
            loud += 1
            if specSent { specSent = false; onResume?() }
            quiet = 0
        } else {
            quiet += 1
        }
        if quiet == specSilence && !specSent && loud >= minLoud { specSent = true; onSpeculative?(clip) }
        if quiet >= endSilence || frames >= maxFrames {
            let c = clip, keep = loud >= minLoud
            speaking = false; clip = []; ring = []; recent = []; loud = 0; quiet = 0; specSent = false
            onEndpoint?(c, keep)
            return
        }
        if sinceLive >= liveEvery && quiet < specSilence { sinceLive = 0; onLive?(clip) }
    }
}

/// Glues the VAD to Whisper. All VAD work runs on `q`; Whisper requests run one at a time on `wq`.
final class Ear {
    let whisper: Whisper
    let vad = VAD()
    private let q = DispatchQueue(label: "claudevoice.ear")
    private let wq = DispatchQueue(label: "claudevoice.whisper")
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var pending: [Float] = []
    private var gen = 0                 // bumps on every new utterance
    private var specId = 0, specValid = false
    private var specResults: [Int: Heard] = [:]   // only touched on wq
    private var inFlight = 0                       // only touched on wq
    private var endpointAt = Date()
    var awaitingAnswer: () -> Bool = { false }

    // Callbacks arrive on the main thread.
    var onSpeechStart: (() -> Void)?
    var onPartial: ((String) -> Void)?
    var onUtterance: ((String, Int) -> Void)?   // text, ms from endpoint to text
    var onDropped: (() -> Void)?
    var onLevel: ((Float) -> Void)?

    init(whisper: Whisper) {
        self.whisper = whisper
        vad.onStart = { [weak self] in
            guard let self else { return }
            self.gen += 1; self.specValid = false
            DispatchQueue.main.async { self.onSpeechStart?() }
        }
        vad.onLive = { [weak self] clip in
            guard let self else { return }
            let g = self.gen
            self.wq.async {
                guard self.inFlight == 0 else { return }
                self.inFlight += 1; defer { self.inFlight -= 1 }
                guard let h = self.whisper.transcribe(clip), !h.text.isEmpty else { return }
                self.q.async {
                    guard g == self.gen, self.vad.speaking else { return }
                    DispatchQueue.main.async { self.onPartial?(h.text) }
                }
            }
        }
        vad.onSpeculative = { [weak self] clip in
            guard let self else { return }
            self.specId += 1; self.specValid = true
            let id = self.specId
            self.wq.async {
                self.inFlight += 1; defer { self.inFlight -= 1 }
                if let h = self.whisper.transcribe(clip) { self.specResults[id] = h }
            }
        }
        vad.onResume = { [weak self] in self?.specValid = false }
        vad.onEndpoint = { [weak self] clip, keep in
            guard let self else { return }
            self.endpointAt = Date()
            guard keep else {
                log("drop: too short (\(clip.count / 16) ms)")
                DispatchQueue.main.async { self.onDropped?() }
                return
            }
            let useSpec = self.specValid ? self.specId : 0
            self.specValid = false
            let at = self.endpointAt
            self.wq.async {
                self.inFlight += 1; defer { self.inFlight -= 1 }
                var h = useSpec > 0 ? self.specResults[useSpec] : nil
                let path = h == nil ? "full" : "speculative"
                if h == nil { h = self.whisper.transcribe(clip) }
                self.specResults = [:]
                let took = ms(since: at)
                guard let heard = h else {
                    log("drop: whisper gave no result")
                    DispatchQueue.main.async { self.onDropped?() }
                    return
                }
                let awaiting = DispatchQueue.main.sync { self.awaitingAnswer() }
                if let why = Whisper.dropReason(heard, awaitingAnswer: awaiting) {
                    log("drop (\(why)): \"\(heard.text)\"")
                    DispatchQueue.main.async { self.onDropped?() }
                    return
                }
                log("heard (\(path), endpoint→text \(took) ms, \(clip.count / 16) ms audio): \(heard.text)")
                DispatchQueue.main.async { self.onUtterance?(heard.text, took) }
            }
        }
    }

    // MARK: live microphone

    func start() throws {
        let e = AVAudioEngine()
        let input = e.inputNode
        let inFmt = input.outputFormat(forBus: 0)
        guard inFmt.sampleRate > 0, let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw NSError(domain: "ClaudeVoice", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input"])
        }
        converter = conv
        q.sync { vad.reset(); pending = [] }
        var lastLevel = Date.distantPast
        input.installTap(onBus: 0, bufferSize: 1024, format: inFmt) { [weak self] buf, _ in
            guard let self, let conv = self.converter else { return }
            let cap = AVAudioFrameCount(Double(buf.frameLength) * 16000 / inFmt.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buf
            }
            guard let ch = out.floatChannelData?[0], out.frameLength > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
            if Date().timeIntervalSince(lastLevel) > 0.08 {
                lastLevel = Date()
                let r = VAD.rms(samples)
                DispatchQueue.main.async { self.onLevel?(r) }
            }
            self.q.async { self.push(samples) }
        }
        e.prepare()
        try e.start()
        engine = e
        log("mic on (\(Int(inFmt.sampleRate)) Hz, \(inFmt.channelCount) ch)")
    }

    func stop() {
        if let e = engine {
            e.inputNode.removeTap(onBus: 0)
            e.stop()
            log("mic off")
        }
        engine = nil; converter = nil
        q.sync { vad.reset(); pending = []; gen += 1; specValid = false }
    }

    var isOn: Bool { engine?.isRunning == true }

    private func push(_ s: [Float]) {
        pending += s
        while pending.count >= 320 {
            let f = Array(pending[0..<320]); pending.removeFirst(320)
            vad.feed(f)
        }
    }

    // MARK: file input (tests): feeds a WAV in real time

    func feedFile(_ path: String) throws {
        let f = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              let conv = AVAudioConverter(from: f.processingFormat, to: outFmt) else { return }
        try f.read(into: buf)
        let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(Double(f.length) * 16000 / f.processingFormat.sampleRate) + 64)!
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, st in
            if fed { st.pointee = .endOfStream; return nil }
            fed = true; st.pointee = .haveData; return buf
        }
        var s = Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
        s += [Float](repeating: 0, count: 16000)   // 1 s of trailing silence
        var i = 0
        let t0 = Date()
        while i + 320 <= s.count {
            let frame = Array(s[i..<i + 320])
            q.async { self.vad.feed(frame) }
            i += 320
            let due = t0.addingTimeInterval(Double(i) / 16000)
            let wait = due.timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
    }
}
