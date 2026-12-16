// Fast lane: exact phrases handled on the Mac without Claude. Everything else goes to Claude.
import Foundation

enum Route: Equatable {
    case off
    case stop
    case scroll(String, Int)          // direction, lines
    case key(String)                  // key combo, e.g. "cmd+t"
    case openApp(String)              // app name (as in the index)
    case volume(String)               // up | down | mute | unmute
    case type(String)
    case camera(Bool)                 // live camera on/off
    case photo
    case claude(String)
}

struct Router {
    var awaitingAnswer = false
    var lastScroll: (dir: String, lines: Int, at: Date)?
    var apps: [String: String] = [:]  // lowercased name -> display name

    static let offPhrases: Set<String> = ["off", "turn off", "switch off", "turn yourself off", "stop listening", "go off", "goodbye", "turn it off", "switch yourself off", "voice off", "claude off"]
    static let stopPhrases: Set<String> = ["stop", "cancel", "never mind", "nevermind", "stop that", "hold on", "wait"]
    static let leading = ["hey claude", "okay", "ok", "um", "uh", "so", "hey", "claude", "please"]
    static let trailing = ["thank you", "please", "thanks"]
    static let aliases: [String: String] = [
        "browser": "Safari", "safari": "Safari", "mail": "Mail", "email": "Mail", "calendar": "Calendar",
        "notes": "Notes", "finder": "Finder", "files": "Finder", "music": "Music", "messages": "Messages",
        "whatsapp": "WhatsApp", "telegram": "Telegram", "settings": "System Settings",
        "system settings": "System Settings", "terminal": "Terminal", "brave": "Brave Browser",
    ]
    static let keys: [String: String] = [
        "new tab": "cmd+t", "close tab": "cmd+w", "reopen tab": "cmd+shift+t",
        "next tab": "ctrl+tab", "previous tab": "ctrl+shift+tab",
        "back": "cmd+[", "go back": "cmd+[", "forward": "cmd+]", "go forward": "cmd+]",
        "refresh": "cmd+r", "reload": "cmd+r",
        "page down": "pagedown", "page up": "pageup", "go to the top": "cmd+up", "go to the bottom": "cmd+down",
        "press enter": "return", "press return": "return", "press escape": "escape",
        "press tab": "tab", "press space": "space",
    ]
    static let volumes: [String: String] = ["volume up": "up", "volume down": "down", "mute": "mute", "unmute": "unmute"]
    static let cameraOn: Set<String> = ["camera on", "turn camera on", "turn on the camera", "turn the camera on", "turn on camera", "switch the camera on", "switch on the camera"]
    static let cameraOff: Set<String> = ["camera off", "turn camera off", "turn off the camera", "turn the camera off", "turn off camera", "switch the camera off", "switch off the camera"]
    static let photo: Set<String> = ["take a photo", "take a picture", "take a selfie", "take a photo of me", "take a picture of me", "take my photo", "take my picture"]
    static let repeats: Set<String> = ["more", "again", "a bit more", "keep going", "a little more", "bit more"]

    static func normalise(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "’", with: "'")
        t = String(t.map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " })
        var words = t.split(separator: " ").map(String.init)
        var changed = true
        while changed && !words.isEmpty {
            changed = false
            for f in leading {
                let fw = f.split(separator: " ").map(String.init)
                if words.count > fw.count && Array(words.prefix(fw.count)) == fw { words.removeFirst(fw.count); changed = true; break }
            }
        }
        changed = true
        while changed && !words.isEmpty {
            changed = false
            for f in trailing {
                let fw = f.split(separator: " ").map(String.init)
                if words.count > fw.count && Array(words.suffix(fw.count)) == fw { words.removeLast(fw.count); changed = true; break }
            }
        }
        return words.joined(separator: " ")
    }

    mutating func indexApps() {
        var out: [String: String] = [:]
        for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", home.appendingPathComponent("Applications").path] {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".app") {
                let name = String(f.dropLast(4))
                out[name.lowercased()] = name
            }
        }
        apps = out
    }

    func appName(_ spoken: String) -> String? {
        if let a = Router.aliases[spoken], apps.isEmpty || apps[a.lowercased()] != nil { return a }
        return apps[spoken]
    }

    mutating func route(_ heard: String, now: Date = Date()) -> Route {
        let n = Router.normalise(heard)
        if Router.offPhrases.contains(n) { return .off }
        if Router.stopPhrases.contains(n) { return .stop }
        if awaitingAnswer { return .claude(heard) }

        if n.hasPrefix("scroll ") {
            let rest = n.dropFirst(7).split(separator: " ").map(String.init)
            if let dir = rest.first, ["up", "down"].contains(dir) {
                let tail = rest.dropFirst().joined(separator: " ")
                let amounts = ["": 5, "a bit": 2, "a little": 2, "a lot": 10]
                if let lines = amounts[tail] { lastScroll = (dir, lines, now); return .scroll(dir, lines) }
            }
        }
        if Router.repeats.contains(n), let s = lastScroll, now.timeIntervalSince(s.at) < 15 {
            lastScroll = (s.dir, s.lines, now); return .scroll(s.dir, s.lines)
        }
        if Router.cameraOn.contains(n) { return .camera(true) }
        if Router.cameraOff.contains(n) { return .camera(false) }
        if Router.photo.contains(n) { return .photo }
        if let k = Router.keys[n] { return .key(k) }
        if let v = Router.volumes[n] { return .volume(v) }
        if n.hasPrefix("open ") {
            let name = String(n.dropFirst(5)).replacingOccurrences(of: "the ", with: "")
            if let a = appName(name) { return .openApp(a) }
        }
        if n.hasPrefix("type ") {
            // Keep his original wording and punctuation after the word "type".
            if let r = heard.range(of: "type", options: .caseInsensitive) {
                var t = heard[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if t.hasSuffix(".") { t.removeLast() }
                if !t.isEmpty { return .type(t) }
            }
        }
        return .claude(heard)
    }
}
