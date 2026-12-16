// The app's hands: read the front window through Accessibility and click / type / key / scroll / open.
// Runs inside Claude Voice.app (the only process that holds the permissions). Claude reaches it through
// the `--mcp` relay and the control socket. Every action is refused while the session is OFF.
import AppKit
import ApplicationServices

/// Thread-safe flags shared between the main thread and tool calls.
final class Shared {
    static let s = Shared()
    private let lock = NSLock()
    private var _on = false, _abort = 0, _lastHeard = "", _live = false
    var cameraLive: Bool { get { lock.withLock { _live } } set { lock.withLock { _live = newValue } } }
    var on: Bool { get { lock.withLock { _on } } set { lock.withLock { _on = newValue } } }
    var abortGen: Int { lock.withLock { _abort } }
    func abort() { lock.withLock { _abort += 1 } }
    var lastHeard: String { get { lock.withLock { _lastHeard } } set { lock.withLock { _lastHeard = newValue } } }
}

typealias ToolResult = (ok: Bool, content: [[String: Any]])

final class Hands {
    let eyes = Eyes()
    let camera = Camera()
    private var registry: [String: AXUIElement] = [:]
    private var enhanced: Set<pid_t> = []
    private let q = DispatchQueue(label: "claudevoice.hands")
    var appIndex: () -> [String: String] = { [:] }

    static let pressable: Set<String> = ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXMenuButton", "AXPopUpButton",
                                         "AXMenuItem", "AXDisclosureTriangle", "AXTab", "AXMenuBarItem", "AXSwitch", "AXToggle"]
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"]
    static let gateTarget = #"^(send|post|publish|tweet|reply|buy|pay|place order|checkout|submit|delete|move to bin|empty bin|confirm)\b"#
    static let gateYes = #"^(yes|yeah|yep|yup|go|go ahead|do it|send|send it|confirm|ok send|okay send|yes please|yes send it)$"#
    static let messagingApps: Set<String> = ["Mail", "Messages", "WhatsApp", "Telegram"]

    func clearState() { q.async { self.registry = [:]; self.eyes.last = nil } }

    /// Serialises tool calls so two actions never overlap.
    func call(_ name: String, _ args: [String: Any]) -> ToolResult {
        guard Shared.s.on else { return (false, [text("Session is off.")]) }
        let gen = Shared.s.abortGen
        let t0 = Date()
        let r: ToolResult = q.sync {
            switch name {
            case "see": return see(screenshot: args["screenshot"] as? Bool ?? false)
            case "click": return click(args, gen: gen)
            case "type": return type(args, gen: gen)
            case "key": return key(args["combo"] as? String ?? "", gen: gen)
            case "scroll": return scroll(args["direction"] as? String ?? "down", lines: (args["amount"] as? Int ?? 3) * 3, id: args["id"] as? String)
            case "open": return open(args["target"] as? String ?? "")
            case "camera": return cameraTool(save: args["save"] as? Bool ?? false)
            default: return (false, [text("Unknown tool \(name)")])
            }
        }
        log("hands \(name) \(r.ok ? "ok" : "ERR") \(ms(since: t0)) ms")
        return r
    }

    func text(_ s: String) -> [String: Any] { ["type": "text", "text": s] }

    // MARK: AX helpers

    static func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    static func str(_ e: AXUIElement, _ a: String) -> String? {
        guard let v = attr(e, a) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(e, &names) == .success ? (names as? [String] ?? []) : []
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] {
        (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }
    static func label(_ e: AXUIElement) -> String {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
            if let s = str(e, a)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        // Links and cells often keep their text in a child.
        for c in children(e).prefix(4) {
            if let s = str(c, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, str(c, kAXRoleAttribute) == "AXStaticText" { return s }
        }
        return ""
    }
    static func clip(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? String(one.prefix(n - 1)) + "…" : one
    }

    func frontApp() -> (NSRunningApplication?, AXUIElement?, AXUIElement?) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return (nil, nil, nil) }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 1.0)
        if !enhanced.contains(app.processIdentifier) {
            enhanced.insert(app.processIdentifier)
            let id = app.bundleIdentifier ?? ""
            AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if id.contains("chrome") || id.contains("brave") || id.contains("Chromium") || id.contains("edge") {
                AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
        }
        let win = (Hands.attr(ax, kAXFocusedWindowAttribute) ?? Hands.attr(ax, kAXMainWindowAttribute)).map { $0 as! AXUIElement }
        return (app, ax, win)
    }

    /// One line for each message to Claude: [front: app | window | focused | time]
    func context() -> String {
        let (app, ax, win) = q.sync { frontApp() }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        var focused = "-"
        if let ax, let fe = Hands.attr(ax, kAXFocusedUIElementAttribute) {
            let e = fe as! AXUIElement
            focused = "\(Hands.str(e, kAXRoleAttribute) ?? "?") \"\(Hands.clip(Hands.label(e), 30))\""
        }
        let title = win.flatMap { Hands.str($0, kAXTitleAttribute) } ?? ""
        return "[front: \(app?.localizedName ?? "?") | window: \"\(Hands.clip(title, 60))\" | focused: \(focused) | time \(f.string(from: Date()))]"
    }

    func nowLine() -> String {
        Thread.sleep(forTimeInterval: 0.25)
        let (app, _, win) = frontApp()
        let title = win.flatMap { Hands.str($0, kAXTitleAttribute) } ?? ""
        return "Now: \(app?.localizedName ?? "?") | \"\(Hands.clip(title, 60))\""
    }

    // MARK: see

    func see(screenshot: Bool) -> ToolResult {
        let (app, ax, win) = frontApp()
        guard let app, let ax else { return (false, [text("No front app.")]) }
        registry = [:]
        var lines: [String] = []
        var visited = 0, statics = 0, n = 0
        // Only list things actually on a screen (web pages keep off-screen items in the tree).
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let screens = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        let focusedEl = Hands.attr(ax, kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
        var focusedId = "-"
        func add(_ e: AXUIElement, _ desc: String) {
            n += 1
            let id = "e\(n)"
            registry[id] = e
            if let f = focusedEl, CFEqual(f, e) { focusedId = id }
            lines.append("\(id) \(desc)")
        }
        func walk(_ e: AXUIElement, depth: Int) {
            guard visited < 4000, lines.count < 150, depth < 40 else { return }
            visited += 1
            let role = Hands.str(e, kAXRoleAttribute) ?? ""
            let sub = Hands.str(e, kAXSubroleAttribute) ?? ""
            if let fr = Hands.frame(e), fr.width > 1, fr.height > 1, screens.contains(where: { $0.intersects(fr) }) {
                let pos = "(x=\(Int(fr.midX)),y=\(Int(fr.midY)))"
                let name = role.replacingOccurrences(of: "AX", with: "").lowercased()
                if Hands.textRoles.contains(role) || sub == "AXSecureTextField" {
                    let secure = sub == "AXSecureTextField" || role == "AXSecureTextField"
                    let val = secure ? "" : Hands.clip(Hands.str(e, kAXValueAttribute) ?? "", 80)
                    add(e, "\(secure ? "password field" : name) \"\(Hands.clip(Hands.label(e), 50))\"\(val.isEmpty ? "" : " value=\"\(val)\"") \(pos)")
                } else if Hands.pressable.contains(role) || ((role == "AXRow" || role == "AXCell" || role == "AXImage" || role == "AXGroup") && Hands.actions(e).contains(kAXPressAction as String) && !Hands.label(e).isEmpty) {
                    var extra = ""
                    if role == "AXCheckBox" || role == "AXRadioButton" { extra = (Hands.str(e, kAXValueAttribute) == "1") ? " [on]" : " [off]" }
                    add(e, "\(name) \"\(Hands.clip(Hands.label(e), 60))\"\(extra) \(pos)")
                } else if role == "AXStaticText" && statics < 40 {
                    let v = Hands.clip(Hands.str(e, kAXValueAttribute) ?? Hands.label(e), 80)
                    if !v.isEmpty { statics += 1; add(e, "text \"\(v)\" \(pos)") }
                }
            }
            for c in Hands.children(e) { walk(c, depth: depth + 1) }
        }
        if let win { walk(win, depth: 0) }
        let title = win.flatMap { Hands.str($0, kAXTitleAttribute) } ?? "(no window)"
        var out = "App: \(app.localizedName ?? "?") | Window: \"\(Hands.clip(title, 80))\" | Focused: \(focusedId)\n"
        out += lines.isEmpty ? "(no readable controls; try screenshot:true)" : lines.joined(separator: "\n")
        if lines.count >= 150 { out += "\n(list cut at 150 items)" }
        var content: [[String: Any]] = [text(out)]
        if screenshot {
            if let shot = eyes.capture(windowFrame: win.flatMap { Hands.frame($0) }) {
                content.append(["type": "image", "data": shot.base64, "mimeType": "image/jpeg"])
                content.append(text("Screenshot \(shot.width)×\(shot.height) of display \(shot.index); click x,y in these pixels."))
            } else {
                content.append(text("Screenshot failed: allow Claude Voice in Screen & System Audio Recording."))
            }
        }
        return (true, content)
    }

    // MARK: camera

    func cameraTool(save: Bool) -> ToolResult {
        guard Camera.permitted else { return (false, [text("Camera not allowed: ask him to allow Claude Voice in Privacy & Security › Camera.")]) }
        guard let img = camera.frame(keepRunning: Shared.s.cameraLive) else { return (false, [text("Couldn't get a picture from the camera.")]) }
        var content: [[String: Any]] = []
        if let d = Camera.jpeg(img, longest: 1024, quality: 0.7) {
            content.append(["type": "image", "data": d.base64EncodedString(), "mimeType": "image/jpeg"])
        }
        if save, let path = Camera.save(img) { content.append(text("Photo saved to \(path).")) }
        else { content.append(text("Camera photo of him just now (not saved).")) }
        return (true, content)
    }

    // MARK: safety gate

    func gateBlocks(_ label: String) -> Bool {
        let l = label.lowercased().trimmingCharacters(in: .whitespaces)
        guard l.range(of: Hands.gateTarget, options: .regularExpression) != nil else { return false }
        let heard = Router.normalise(Shared.s.lastHeard)
        return heard.range(of: Hands.gateYes, options: .regularExpression) == nil
    }

    // MARK: click

    func click(_ a: [String: Any], gen: Int) -> ToolResult {
        let right = (a["button"] as? String) == "right", double = a["double"] as? Bool ?? false
        var point: CGPoint?
        var target: AXUIElement?
        if let id = a["id"] as? String {
            guard let e = registry[id] else { return (false, [text("Unknown id \(id); call see again.")]) }
            target = e
        } else if let x = (a["x"] as? NSNumber)?.doubleValue, let y = (a["y"] as? NSNumber)?.doubleValue {
            guard let shot = eyes.last else { return (false, [text("Take a screenshot first (see screenshot:true), then click in its pixels.")]) }
            let p = Eyes.toGlobal(x: x, y: y, shot: shot)
            point = p
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success { target = hit }
        } else { return (false, [text("Give id, or x and y.")]) }

        let lbl = target.map { Hands.label($0) } ?? ""
        if gateBlocks(lbl) { log("gate blocked click on \"\(lbl)\""); return (false, [text("NEEDS_CONFIRMATION: ask him first (\"\(lbl)\").")]) }
        guard Shared.s.abortGen == gen, Shared.s.on else { return (false, [text("Stopped by user.")]) }

        let role = target.flatMap { Hands.str($0, kAXRoleAttribute) } ?? ""
        if point == nil, let e = target, !right, !double, Hands.pressable.contains(role) || role == "AXRow" || role == "AXCell",
           Hands.actions(e).contains(kAXPressAction as String), AXUIElementPerformAction(e, kAXPressAction as CFString) == .success {
            return (true, [text("Pressed \(role.replacingOccurrences(of: "AX", with: "").lowercased()) \"\(lbl)\". \(nowLine())")])
        }
        if point == nil, let e = target, let f = Hands.frame(e) { point = CGPoint(x: f.midX, y: f.midY) }
        guard let p = point else { return (false, [text("That element has no position on screen.")]) }
        Hands.mouseClick(at: p, right: right, double: double)
        return (true, [text("Clicked\(lbl.isEmpty ? "" : " \"\(lbl)\"") at \(Int(p.x)),\(Int(p.y)). \(nowLine())")])
    }

    static func mouseClick(at p: CGPoint, right: Bool = false, double: Bool = false) {
        let src = CGEventSource(stateID: .hidSystemState)
        let (down, up, btn): (CGEventType, CGEventType, CGMouseButton) = right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: btn)?.post(tap: .cghidEventTap)
        for i in 1...(double ? 2 : 1) {
            let d = CGEvent(mouseEventSource: src, mouseType: down, mouseCursorPosition: p, mouseButton: btn)
            let u = CGEvent(mouseEventSource: src, mouseType: up, mouseCursorPosition: p, mouseButton: btn)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
            usleep(40_000)
        }
    }

    // MARK: type

    func type(_ a: [String: Any], gen: Int) -> ToolResult {
        guard let s = a["text"] as? String else { return (false, [text("No text.")]) }
        if let id = a["id"] as? String {
            guard let e = registry[id] else { return (false, [text("Unknown id \(id); call see again.")]) }
            if AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) != .success, let f = Hands.frame(e) {
                Hands.mouseClick(at: CGPoint(x: f.midX, y: f.midY))
            }
            usleep(120_000)
        }
        if !Hands.typeText(s, gen: gen) { return (false, [text("Stopped by user.")]) }
        if a["submit"] as? Bool == true {
            let r = key("return", gen: gen)
            if !r.ok { return r }
        }
        return (true, [text("Typed \(s.count) characters\(a["submit"] as? Bool == true ? " and pressed Return" : ""). \(nowLine())")])
    }

    static func typeText(_ s: String, gen: Int) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)
        if s.count > 300 {
            let pb = NSPasteboard.general
            let saved = pb.string(forType: .string)
            pb.clearContents(); pb.setString(s, forType: .string)
            postKey(9, flags: .maskCommand)   // cmd+v
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                pb.clearContents(); if let saved { pb.setString(saved, forType: .string) }
            }
            return true
        }
        let units = Array(s.utf16)
        var i = 0
        while i < units.count {
            guard Shared.s.abortGen == gen, Shared.s.on else { return false }
            var chunk = Array(units[i..<min(i + 20, units.count)])
            // Don't split a surrogate pair.
            if let last = chunk.last, UTF16.isLeadSurrogate(last), i + chunk.count < units.count { chunk.append(units[i + chunk.count]) }
            let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
            let u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            chunk.withUnsafeBufferPointer { b in
                d?.keyboardSetUnicodeString(stringLength: b.count, unicodeString: b.baseAddress)
                u?.keyboardSetUnicodeString(stringLength: b.count, unicodeString: b.baseAddress)
            }
            d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
            i += chunk.count
            usleep(8_000)
        }
        return true
    }

    // MARK: key

    static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
            "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
            "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
            "n": 45, "m": 46, ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        let f: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, c) in f.enumerated() { m["f\(i + 1)"] = c }
        return m
    }()

    static func parseCombo(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
        var flags = CGEventFlags()
        var keyName = ""
        let parts = combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        for (i, p) in parts.enumerated() {
            switch p {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "fn": flags.insert(.maskSecondaryFn)
            case "": if i == parts.count - 1 { keyName = "=" }   // e.g. "cmd++" — rare
            default: keyName = p
            }
        }
        guard let code = keyCodes[keyName] else { return nil }
        return (code, flags)
    }

    static func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        let u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        d?.flags = flags; u?.flags = flags
        d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
    }

    func key(_ combo: String, gen: Int) -> ToolResult {
        guard let (code, flags) = Hands.parseCombo(combo) else { return (false, [text("Unknown key \(combo).")]) }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let c = combo.lowercased()
        if Hands.messagingApps.contains(app) && (c.contains("return") || c.contains("enter") || c == "cmd+shift+d") && gateBlocks("send") {
            log("gate blocked \(combo) in \(app)")
            return (false, [text("NEEDS_CONFIRMATION: ask him first (this would send in \(app)).")])
        }
        guard Shared.s.abortGen == gen, Shared.s.on else { return (false, [text("Stopped by user.")]) }
        Hands.postKey(code, flags: flags)
        return (true, [text("Pressed \(combo). \(nowLine())")])
    }

    // MARK: scroll

    func scroll(_ dir: String, lines: Int, id: String?) -> ToolResult {
        var p: CGPoint?
        if let id, let e = registry[id], let f = Hands.frame(e) { p = CGPoint(x: f.midX, y: f.midY) }
        if p == nil, case let (_, _, win?) = frontApp(), let f = Hands.frame(win) { p = CGPoint(x: f.midX, y: f.midY) }
        Hands.scrollWheel(dir, lines: lines, at: p)
        return (true, [text("Scrolled \(dir).")])
    }

    static func scrollWheel(_ dir: String, lines: Int, at p: CGPoint?) {
        let n = Int32(max(1, min(60, lines)))
        let dy: Int32 = dir == "up" ? n : dir == "down" ? -n : 0
        let dx: Int32 = dir == "left" ? n : dir == "right" ? -n : 0
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        if let p { e.location = p }
        e.post(tap: .cghidEventTap)
    }

    // MARK: open

    func open(_ target: String) -> ToolResult {
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return (false, [text("Nothing to open.")]) }
        if let u = URL(string: t), let s = u.scheme, s.count > 1, !t.hasPrefix("/") {
            NSWorkspace.shared.open(u)
        } else if FileManager.default.fileExists(atPath: (t as NSString).expandingTildeInPath) {
            NSWorkspace.shared.open(URL(fileURLWithPath: (t as NSString).expandingTildeInPath))
        } else if let name = Hands.findApp(t, index: appIndex()) {
            Hands.openApp(name)
        } else if t.contains(".") && !t.contains(" "), let u = URL(string: "https://\(t)") {
            NSWorkspace.shared.open(u)
        } else {
            return (false, [text("No app or URL called \(t).")])
        }
        Thread.sleep(forTimeInterval: 0.5)
        return (true, [text("Opened \(t). \(nowLine())")])
    }

    static func findApp(_ spoken: String, index: [String: String]) -> String? {
        let s = spoken.lowercased()
        if let a = Router.aliases[s] { return a }
        if let a = index[s] { return a }
        return index.first { $0.key.hasPrefix(s) }?.value ?? index.first { $0.key.contains(s) }?.value
    }

    static func openApp(_ name: String) {
        for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", home.appendingPathComponent("Applications").path, "/System/Library/CoreServices"] {
            let url = URL(fileURLWithPath: "\(dir)/\(name).app")
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
    }

    // MARK: fast lane (called by the app, no Claude)

    func fast(_ r: Route) -> String {
        switch r {
        case .scroll(let dir, let lines):
            var p: CGPoint?
            if case let (_, _, win?) = q.sync(execute: { frontApp() }), let f = Hands.frame(win) { p = CGPoint(x: f.midX, y: f.midY) }
            Hands.scrollWheel(dir, lines: lines, at: p)
            return "Scrolled \(dir)"
        case .key(let combo):
            guard let (c, f) = Hands.parseCombo(combo) else { return "Unknown key" }
            Hands.postKey(c, flags: f); return "Pressed \(combo)"
        case .openApp(let name):
            Hands.openApp(name); return "Opening \(name)"
        case .volume(let v):
            let script: String
            switch v {
            case "up": script = "set volume output volume ((output volume of (get volume settings)) + 12)"
            case "down": script = "set volume output volume ((output volume of (get volume settings)) - 12)"
            case "mute": script = "set volume with output muted"
            default: script = "set volume without output muted"
            }
            var err: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&err)
            return v == "up" || v == "down" ? "Volume \(v)" : (v == "mute" ? "Muted" : "Unmuted")
        case .type(let t):
            _ = Hands.typeText(t, gen: Shared.s.abortGen); return "Typed"
        case .photo:
            guard Camera.permitted else { return "Allow the camera first" }
            guard let img = camera.frame(keepRunning: Shared.s.cameraLive), Camera.save(img) != nil else { return "Camera didn't work" }
            return "Photo saved"
        default: return ""
        }
    }
}
