// Menu-bar icon + session state machine. Click = ON (listen, see, act); say "off" or click again = OFF.
import AppKit
import AVFoundation

final class App: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    let prompter = Teleprompter()
    let whisper = Whisper()
    lazy var ear = Ear(whisper: whisper)
    let brain = Brain()
    let hands = Hands()
    let control = ControlServer()
    var router = Router()
    var on = false
    var starting = false
    var lastOff = Date.distantPast
    var pulseTimer: Timer?
    var pendingAsk: ControlServer.Reply?
    var lastHeardShown = ""
    let bg = DispatchQueue(label: "claudevoice.bg")

    var account: String {
        get { UserDefaults.standard.string(forKey: "account") ?? "default" }
        set { UserDefaults.standard.set(newValue, forKey: "account") }
    }
    var model: String {
        get { UserDefaults.standard.string(forKey: "model") ?? "sonnet" }
        set { UserDefaults.standard.set(newValue, forKey: "model") }
    }
    var showLive: Bool {
        get { UserDefaults.standard.object(forKey: "showLive") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showLive") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = "Claude Voice — click to turn on"
        setIcon()
        router.indexApps()
        hands.appIndex = { [weak self] in self?.router.apps ?? [:] }
        UserDefaults.standard.register(defaults: ["cameraLive": true])
        Shared.s.cameraLive = UserDefaults.standard.bool(forKey: "cameraLive")

        ear.awaitingAnswer = { [weak self] in self?.router.awaitingAnswer ?? false }
        ear.onLevel = { [weak self] r in self?.prompter.setLevel(r) }
        ear.onSpeechStart = { [weak self] in
            guard let self, self.on else { return }
            if self.prompter.state == .listening || self.prompter.state == .reply {
                self.prompter.show(.hearing, text: nil)
            } else if self.prompter.state == .question {
                self.prompter.setStatus("Hearing you")
            }
        }
        ear.onPartial = { [weak self] t in
            guard let self, self.on, self.showLive, self.prompter.state == .hearing else { return }
            self.prompter.show(.hearing, text: t)
        }
        ear.onDropped = { [weak self] in
            guard let self, self.on else { return }
            if self.prompter.state == .hearing { self.prompter.show(.listening) }
            if self.prompter.state == .question { self.prompter.setStatus("Say your answer") }
        }
        ear.onUtterance = { [weak self] t, _ in self?.heard(t) }

        brain.onText = { [weak self] t in
            guard let self, self.on, self.brain.busy > 0 else { return }
            let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if s != "-" && !s.hasSuffix("?") { self.prompter.show(.doing, text: s, status: self.prompter.state == .doing ? nil : "Working") }
        }
        brain.onStep = { [weak self] step, _ in
            guard let self, self.on else { return }
            if self.prompter.state == .doing { self.prompter.setStatus(step, doing: true) }
            else { self.prompter.show(.doing, text: self.lastHeardShown, status: step) }
        }
        brain.onResult = { [weak self] text, isErr in self?.result(text, isErr) }
        brain.onNotice = { [weak self] s in
            guard let self, self.on else { return }
            if s.hasPrefix("Claude limit") { self.prompter.show(.error, text: s); self.finishAsk(s) }
            else { self.prompter.setStatus(s) }
        }
        brain.onDied = { [weak self] e in
            guard let self, self.on else { return }
            self.prompter.show(.error, text: "Claude stopped: \(e)")
            self.finishAsk("error: \(e)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.turnOff(reason: "brain died") }
        }

        control.handler = { [weak self] req, reply in
            guard let self else { return reply(["ok": false]) }
            let op = req["op"] as? String ?? ""
            if op == "tool" {
                let r = self.hands.call(req["name"] as? String ?? "", req["args"] as? [String: Any] ?? [:])
                return reply(["ok": r.ok, "content": r.content])
            }
            DispatchQueue.main.async { self.controlOp(op, req, reply) }
        }
        control.start()
        log("app started (account \(account), model \(model))")
    }

    func applicationWillTerminate(_ n: Notification) {
        if on { turnOff(reason: "quit") }
        whisper.terminateNow()
        control.stop()
    }

    // MARK: control socket ops (main thread)

    func controlOp(_ op: String, _ req: [String: Any], _ reply: @escaping ControlServer.Reply) {
        switch op {
        case "on":
            if !on { turnOn() }
            reply(["ok": true])
        case "off":
            if on { turnOff(reason: "control") }
            reply(["ok": true])
        case "status":
            reply(["ok": true, "on": on, "mic": ear.isOn, "brain": brain.running ? brain.sessionId : NSNull(),
                   "panel": prompter.state == .hidden ? "hidden" : "\(prompter.state)", "awaiting": router.awaitingAnswer,
                   "turns": brain.turns, "account": account, "model": model])
        case "ask":
            guard on else { return reply(["ok": false, "reply": "Session is off."]) }
            finishAsk("superseded")
            pendingAsk = reply
            heard(req["text"] as? String ?? "")
        default:
            reply(["ok": false, "error": "unknown op"])
        }
    }

    func finishAsk(_ s: String) {
        if let r = pendingAsk { pendingAsk = nil; r(["ok": true, "reply": s]) }
    }

    // MARK: menu bar

    func setIcon() {
        guard let b = item.button else { return }
        let base = NSImage(systemSymbolName: on ? "waveform.circle.fill" : "waveform.circle", accessibilityDescription: "Claude Voice")
        if on, let img = base?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [coral])) {
            img.isTemplate = false; b.image = img
        } else {
            base?.isTemplate = true; b.image = base
        }
        b.toolTip = on ? "Claude Voice is on — say \u{201C}off\u{201D} or click to turn off" : "Claude Voice — click to turn on"
        b.alphaValue = 1
    }

    func setBusy(_ busy: Bool) {
        if busy && pulseTimer == nil {
            var up = false
            pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                up.toggle()
                NSAnimationContext.runAnimationGroup { c in c.duration = 0.55; self?.item.button?.animator().alphaValue = up ? 1 : 0.45 }
            }
        } else if !busy {
            pulseTimer?.invalidate(); pulseTimer = nil
            item.button?.alphaValue = 1
        }
    }

    @objc func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu(); return }
        on || starting ? turnOff(reason: "click") : turnOn()
    }

    func showMenu() {
        let m = NSMenu()
        func add(_ t: String, _ sel: Selector?, on: Bool = false, enabled: Bool = true) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: ""); i.target = self
            i.state = on ? .on : .off; i.isEnabled = enabled; m.addItem(i); return i
        }
        _ = add(self.on ? (brain.busy > 0 ? "On · working" : "On · listening") : "Off — click the icon to start", nil, enabled: false)
        m.addItem(.separator())
        let mod = NSMenu()
        for (k, t) in [("sonnet", "Sonnet (smarter)"), ("haiku", "Haiku (quicker)")] {
            let i = NSMenuItem(title: t, action: #selector(pickModel(_:)), keyEquivalent: ""); i.target = self
            i.representedObject = k; i.state = model == k ? .on : .off; mod.addItem(i)
        }
        add("Model", nil).submenu = mod
        _ = add("Show what I'm hearing", #selector(toggleLive), on: showLive)
        _ = add("Camera: see me while on", #selector(toggleCamera), on: Shared.s.cameraLive)
        _ = add("New conversation", #selector(newConversation))
        m.addItem(.separator())
        _ = add("Open activity log", #selector(openLog))
        _ = add("Permissions…", #selector(openPermissions))
        _ = add("Start at login", #selector(toggleLogin), on: FileManager.default.fileExists(atPath: App.loginPlist.path))
        m.addItem(.separator())
        _ = add("Quit Claude Voice", #selector(quit))
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc func pickAccount(_ s: NSMenuItem) { account = s.representedObject as! String; restartBrainIfOn() }
    @objc func pickModel(_ s: NSMenuItem) { model = s.representedObject as! String; restartBrainIfOn() }
    @objc func toggleLive() { showLive.toggle() }
    @objc func toggleCamera() { setCamera(!Shared.s.cameraLive) }

    /// Live camera on/off. Remembered between sessions; only ever runs while the session is ON.
    @discardableResult func setCamera(_ live: Bool) -> String {
        Shared.s.cameraLive = live
        UserDefaults.standard.set(live, forKey: "cameraLive")
        guard on else { return live ? "Camera will be on" : "Camera off" }
        if !live { hands.camera.stop(); return "Camera off" }
        guard Camera.permitted else { askCamera(); return "Allow the camera" }
        bg.async { try? self.hands.camera.start() }
        return "Camera on"
    }

    func askCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    log("camera permission: \(ok)")
                    if ok, self.on, Shared.s.cameraLive { self.bg.async { try? self.hands.camera.start() } }
                }
            }
        case .denied, .restricted:
            prompter.show(.error, text: "Allow Claude Voice in Camera to let me see you.", status: "Listening")
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
        default: break
        }
    }
    @objc func newConversation() { brain.newSession(); restartBrainIfOn(); log("new conversation") }
    @objc func openLog() { NSWorkspace.shared.open(logURL) }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func openPermissions() {
        for p in ["Privacy_Microphone", "Privacy_Accessibility", "Privacy_ScreenCapture", "Privacy_Camera"] {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(p)")!)
        }
    }

    static let loginPlist = home.appendingPathComponent("Library/LaunchAgents/local.claudevoice.plist")
    @objc func toggleLogin() {
        let uid = getuid()
        if FileManager.default.fileExists(atPath: App.loginPlist.path) {
            App.run("/bin/launchctl", ["bootout", "gui/\(uid)", App.loginPlist.path])
            try? FileManager.default.removeItem(at: App.loginPlist)
            log("start at login: off")
        } else {
            let appPath = Bundle.main.bundlePath
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>Label</key><string>local.claudevoice</string>
            <key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-g</string><string>-a</string><string>\(appPath)</string></array>
            <key>RunAtLoad</key><true/>
            </dict></plist>
            """
            try? plist.write(to: App.loginPlist, atomically: true, encoding: .utf8)
            log("start at login: on")
        }
    }

    @discardableResult static func run(_ exe: String, _ args: [String]) -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit(); return p.terminationStatus
    }

    func restartBrainIfOn() {
        guard on else { return }
        brain.stop()
        brain.account = account; brain.model = model
        do { try brain.start(resume: false) } catch { prompter.show(.error, text: "Couldn't start Claude: \(error.localizedDescription)") }
    }

    // MARK: ON / OFF

    func turnOn() {
        guard !on, !starting else { return }
        starting = true
        on = true; setIcon()
        prompter.show(.starting, status: "Starting")
        log("session on")

        // 1. Microphone permission.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    self.starting = false
                    if ok { self.on = false; self.turnOn() } else { self.permissionFail("Microphone", "Privacy_Microphone") }
                }
            }
            return
        case .denied, .restricted:
            starting = false
            permissionFail("Microphone", "Privacy_Microphone"); return
        default: break
        }
        // 2. Accessibility (needed to read and click). Ask, but keep going without it.
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        // 3. Screen recording: ask once.
        if !CGPreflightScreenCaptureAccess() && !UserDefaults.standard.bool(forKey: "askedScreen") {
            UserDefaults.standard.set(true, forKey: "askedScreen")
            CGRequestScreenCaptureAccess()
        }
        Shared.s.on = true
        // 4a. Camera: live if he wants it (asks permission the first time; never blocks the session).
        if Shared.s.cameraLive {
            if Camera.permitted { bg.async { try? self.hands.camera.start() } } else { askCamera() }
        }

        // 4. Brain: resume the same conversation if he was here in the last 10 minutes.
        if Date().timeIntervalSince(lastOff) > 600 || brain.turns >= 30 { brain.newSession() }
        brain.account = account; brain.model = model
        do { try brain.start(resume: brain.turns > 0) } catch {
            prompter.show(.error, text: "Couldn't start Claude: \(error.localizedDescription)")
            starting = false; turnOff(reason: "brain failed"); return
        }
        // 5. Ears: whisper-server, then the mic.
        prompter.show(.starting, status: "Starting ears")
        bg.async {
            let ok = self.whisper.ensure()
            DispatchQueue.main.async {
                self.starting = false
                guard self.on else { return }
                guard ok else {
                    self.prompter.show(.error, text: "Speech recognition didn't start. Check the log.")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.turnOff(reason: "whisper failed") }
                    return
                }
                do { try self.ear.start() } catch {
                    self.prompter.show(.error, text: "I can't hear the microphone: \(error.localizedDescription)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.turnOff(reason: "mic failed") }
                    return
                }
                if trusted { self.prompter.show(.listening) }
                else { self.prompter.show(.error, text: "Allow Claude Voice in Accessibility so I can click and type.", status: "Listening") }
            }
        }
    }

    func permissionFail(_ what: String, _ pane: String) {
        prompter.show(.error, text: "Allow Claude Voice in \(what), then click the icon again.")
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.turnOff(reason: "\(what) permission") }
    }

    func turnOff(reason: String) {
        guard on || starting else { return }
        ear.stop()                       // mic first
        hands.camera.stop()              // then the camera
        Shared.s.on = false
        Shared.s.abort()
        brain.stop()
        hands.clearState()
        router.awaitingAnswer = false
        on = false; starting = false
        lastOff = Date()
        prompter.hide()
        setBusy(false)
        setIcon()
        whisper.scheduleStop()
        finishAsk("Session off.")
        log("session off (\(reason))")
    }

    // MARK: what he said

    func heard(_ raw: String) {
        guard on else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let route = router.route(text)
        log("route: \(route)")
        switch route {
        case .off:
            finishAsk("Turning off.")
            turnOff(reason: "voice")
        case .stop:
            Shared.s.abort()
            if brain.busy > 0 { brain.interrupt(); prompter.show(.reply, text: "Stopped.") }
            else { prompter.flash("Nothing running") }
            router.awaitingAnswer = false
            finishAsk("Stopped.")
        case .claude(let t):
            let answering = router.awaitingAnswer
            router.awaitingAnswer = false
            Shared.s.lastHeard = t
            lastHeardShown = t
            prompter.show(.thinking, text: t)
            setBusy(true)
            bg.async {
                let ctx = self.hands.context()
                // Live camera: a fresh photo of him goes with what he just said.
                var photo: Data?
                if Shared.s.cameraLive, self.hands.camera.running, let img = self.hands.camera.frame(keepRunning: true) {
                    photo = Camera.jpeg(img, longest: 768, quality: 0.6)
                }
                DispatchQueue.main.async {
                    guard self.on else { return }
                    self.brain.send("\(answering ? "[answer to your question] " : "")\(ctx)\(photo != nil ? "\n[camera photo of him attached]" : "")\n\(t)", image: photo)
                }
            }
        case .camera(let live):
            let s = setCamera(live)
            prompter.flash(s); finishAsk(s)
        default:
            if case .photo = route { prompter.flash("Taking a photo") }
            bg.async {
                let s = self.hands.fast(route)
                DispatchQueue.main.async {
                    guard self.on else { return }
                    if self.brain.busy == 0 { self.prompter.flash(s) }
                    self.finishAsk(s)
                }
            }
        }
    }

    func result(_ text: String, _ isErr: Bool) {
        guard on else { return }
        if brain.busy > 0 { return }     // more turns queued; keep working
        setBusy(false)
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        finishAsk(t.isEmpty ? "(no reply)" : t)
        if t == "-" || t.isEmpty { prompter.show(.listening); return }
        if t == "Stopped." { prompter.show(.reply, text: t); return }
        if t.hasSuffix("?") && !isErr {
            router.awaitingAnswer = true
            prompter.show(.question, text: t)
        } else {
            prompter.show(isErr ? .error : .reply, text: t)
        }
        // Fresh conversation after 30 turns, at an idle moment.
        if brain.turns >= 30 && !router.awaitingAnswer {
            brain.stop(); brain.newSession()
            try? brain.start(resume: false)
            log("fresh session after 30 turns")
        }
    }
}
