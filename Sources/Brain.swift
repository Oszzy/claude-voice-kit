// One persistent `claude -p` process per session, fed with stream-json user turns over stdin.
import Foundation

let systemPrompt = """
You are Claude Voice. The user is talking to you hands-free through their Mac's microphone; you act on their Mac and they read your replies on a teleprompter under the MacBook notch. Their words come from speech-to-text: quietly fix obvious mis-hearings. Each message starts with [front: app | window | focused element | time] captured when he finished speaking.

ACT FIRST. Do the task, then report. Use the mac tools for anything on screen:
- Call see first; it lists the front window's controls as e1, e2… Click by id (click id=e7) and type into ids. Only add screenshot:true when the list doesn't show what you need (images, canvases, games), and only then click by x,y in that screenshot's pixels.
- After each action the tool reports the new front app/window; call see again only if you need new ids.
- Use open for apps and URLs, key for shortcuts, scroll for scrolling. Use Bash (osascript, open, shortcuts) for background jobs (Mail, Calendar, files) that don't need the screen.
- Don't move to a different app or window unless the task needs it.

REPLIES are shown, not spoken: one short sentence, 15 words max, plain words, no markdown, no lists, no emoji. Say what you did ("Opened Reed and searched lab jobs."). If you need a choice, ask one question that ends with "?" and tell them how to answer ("Send it to Sam? Say yes or no." / "Which one: first, second or third?"). Their next message is the answer.

CONFIRM FIRST before anything outward-facing or hard to undo: sending or replying to messages or email, posting, publishing, buying or paying, submitting forms, deleting files or data, changing account or system settings. Ask once, with the exact recipient and a short gist, and wait for a spoken yes. If a mac tool returns NEEDS_CONFIRMATION, ask. Names heard by voice may be misspelled: confirm unusual names.

If the message is clearly not meant for you (background video or TV, them talking to someone else, half a sentence of noise), do nothing and reply with exactly: -

CAMERA: when a message includes a photo, it was taken by the Mac's camera as they finished speaking, so you can see them live. Use it when it helps (what they're holding or pointing at, how something looks, "can you see me"). Don't describe or comment on his appearance unless asked. The camera tool takes a fresh photo; use save:true only when asked to take or keep a photo.

Never lock the screen or run lock-mac, whatever was heard; the word "lock" is not a command here. "Off" and "stop" are handled by the app before they reach you. If something fails twice, stop and say what blocked you in one sentence.
"""

final class Brain {
    private var proc: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var errText = ""
    private(set) var sessionId = UUID().uuidString.lowercased()
    private(set) var turns = 0
    private(set) var busy = 0          // turns sent but not finished
    private var lastText = ""
    private var restarted = false
    private var stopping = false
    var account = "default"
    var model = "sonnet"
    var turnStart = Date()

    // Callbacks on the main thread.
    var onText: ((String) -> Void)?
    var onStep: ((String, String) -> Void)?         // human step, tool name
    var onResult: ((String, Bool) -> Void)?         // final text, isError
    var onNotice: ((String) -> Void)?               // e.g. usage limit
    var onDied: ((String) -> Void)?

    var running: Bool { proc?.isRunning == true }

    func start(resume: Bool = false) throws {
        stopping = false
        let p = Process()
        p.executableURL = home.appendingPathComponent(".local/bin/claude")
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let mcp = "{\"mcpServers\":{\"mac\":{\"command\":\"\(exe)\",\"args\":[\"--mcp\"]}}}"
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--model", model, "--fallback-model", model == "haiku" ? "sonnet" : "haiku", "--effort", "low",
                    "--permission-mode", "auto", "--permission-prompts", "none",
                    "--tools", "Bash,Read,Write,Edit,Glob,Grep,WebSearch,WebFetch",
                    "--mcp-config", mcp, "--strict-mcp-config",
                    "--allowedTools", "mcp__mac__see", "mcp__mac__click", "mcp__mac__type", "mcp__mac__key", "mcp__mac__scroll", "mcp__mac__open", "mcp__mac__camera",
                    "--disallowedTools", "AskUserQuestion",
                    "--append-system-prompt", systemPrompt]
        if resume { args += ["--resume", sessionId] } else { args += ["--session-id", sessionId, "-n", "Claude Voice"] }
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("CLAUDE_CODE_") || k == "CLAUDECODE" { env[k] = nil }
        env["PATH"] = "\(home.path)/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        
        p.environment = env
        p.currentDirectoryURL = home
        let inPipe = Pipe(), out = Pipe(), err = Pipe()
        p.standardInput = inPipe; p.standardOutput = out; p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            DispatchQueue.main.async { self?.feed(d) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.errText = String(((self?.errText ?? "") + s).suffix(2000)) }
        }
        p.terminationHandler = { [weak self] pr in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { self?.exited(pr) }
        }
        try p.run()
        proc = p
        stdin = inPipe.fileHandleForWriting
        buffer = Data(); busy = 0
        log("brain started (\(model), account \(account), session \(sessionId)\(resume ? ", resumed" : ""))")
    }

    func send(_ text: String, image: Data? = nil) {
        guard let stdin else { return }
        if busy == 0 { turnStart = Date() }
        busy += 1; turns += 1; lastText = ""
        var content: Any = text
        if let image {
            content = [["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image.base64EncodedString()]],
                       ["type": "text", "text": text]]
        }
        let msg: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        stdin.write(jsonLine(msg))
    }

    func interrupt() {
        guard let stdin, busy > 0 else { return }
        let req: [String: Any] = ["type": "control_request", "request_id": "int-\(UUID().uuidString.prefix(8))", "request": ["subtype": "interrupt"]]
        stdin.write(jsonLine(req))
        log("brain interrupt sent")
    }

    func stop() {
        stopping = true
        interrupt()
        try? stdin?.close(); stdin = nil
        if let p = proc {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
        }
        proc = nil; busy = 0
    }

    func newSession() { sessionId = UUID().uuidString.lowercased(); turns = 0; restarted = false }

    private func exited(_ p: Process) {
        guard !stopping, p === proc || proc == nil else { return }
        proc = nil; stdin = nil; busy = 0
        let e = errText.trimmingCharacters(in: .whitespacesAndNewlines)
        log("brain exited (\(p.terminationStatus)): \(e.suffix(300))")
        if !restarted {
            restarted = true
            do { try start(resume: true); onNotice?("Reconnecting"); return } catch {}
        }
        onDied?(e.isEmpty ? "Claude stopped unexpectedly." : String(e.suffix(160)))
    }

    private func feed(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(o)
        }
    }

    private func handle(_ o: [String: Any]) {
        let type = o["type"] as? String
        if type == "assistant", (o["parent_tool_use_id"] as? String) == nil,
           let msg = o["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] {
            for c in content {
                if c["type"] as? String == "text", let t = c["text"] as? String,
                   !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lastText = t; onText?(t)
                } else if c["type"] as? String == "tool_use" {
                    let name = c["name"] as? String ?? ""
                    let input = c["input"] as? [String: Any] ?? [:]
                    log("tool: \(name) \(String(describing: input).prefix(160)) (+\(ms(since: turnStart)) ms)")
                    onStep?(Brain.describe(name, input), name)
                }
            }
        } else if type == "rate_limit_event", let info = o["rate_limit_info"] as? [String: Any],
                  let status = info["status"] as? String, status != "allowed" {
            var when = ""
            if let r = info["resetsAt"] as? Double {
                let f = DateFormatter(); f.dateFormat = "HH:mm"
                when = ", resets \(f.string(from: Date(timeIntervalSince1970: r > 1e12 ? r / 1000 : r)))"
            }
            log("rate limit: \(status)")
            if status != "allowed_warning" { onNotice?("Claude limit reached\(when)") }
        } else if type == "result" {
            busy = max(0, busy - 1)
            let isErr = (o["is_error"] as? Bool) == true || (o["subtype"] as? String ?? "success") != "success"
            var r = (o["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if r.isEmpty { r = lastText.trimmingCharacters(in: .whitespacesAndNewlines) }
            if (o["subtype"] as? String) == "error_during_execution" && r.isEmpty { r = "Stopped." }
            log("result (\(o["subtype"] as? String ?? "?"), \(ms(since: turnStart)) ms): \(r.prefix(300))")
            if let u = o["usage"] as? [String: Any] {
                let tokens = (u["input_tokens"] as? Int ?? 0) + (u["cache_read_input_tokens"] as? Int ?? 0) + (u["cache_creation_input_tokens"] as? Int ?? 0)
                if tokens > 120_000 { turns = max(turns, 999) }
            }
            onResult?(r, isErr)
            if busy > 0 { turnStart = Date() }
        }
    }

    static func describe(_ name: String, _ input: [String: Any]) -> String {
        func file(_ k: String) -> String { ((input[k] as? String) ?? "").split(separator: "/").last.map(String.init) ?? "" }
        func q(_ s: String) -> String { s.count > 28 ? "\u{201C}\(s.prefix(26))…\u{201D}" : "\u{201C}\(s)\u{201D}" }
        switch name {
        case "Bash": return (input["description"] as? String) ?? "Running a command"
        case "Read": return "Reading \(file("file_path"))"
        case "Write": return "Writing \(file("file_path"))"
        case "Edit": return "Editing \(file("file_path"))"
        case "Glob", "Grep": return "Searching files"
        case "WebSearch": return "Searching the web"
        case "WebFetch": return "Reading a web page"
        case "mcp__mac__see": return (input["screenshot"] as? Bool) == true ? "Looking at the screen" : "Reading the screen"
        case "mcp__mac__click": return "Clicking"
        case "mcp__mac__type": return "Typing \(q(input["text"] as? String ?? ""))"
        case "mcp__mac__key": return "Pressing \(input["combo"] as? String ?? "a key")"
        case "mcp__mac__scroll": return "Scrolling \(input["direction"] as? String ?? "")"
        case "mcp__mac__camera": return (input["save"] as? Bool) == true ? "Taking a photo" : "Looking at you"
        case "mcp__mac__open": return "Opening \(((input["target"] as? String) ?? "").prefix(40))"
        default: return name.hasPrefix("mcp__") ? "Using a tool" : name
        }
    }
}
