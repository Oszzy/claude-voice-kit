// `ClaudeVoice --selftest`: pure-logic checks that need no permissions.
import AppKit

enum SelfTest {
    static func run() -> Int32 {
        var fails = 0, passes = 0
        func check(_ ok: Bool, _ what: String) {
            if ok { passes += 1 } else { fails += 1; print("FAIL  \(what)") }
        }

        // Fast lane
        var r = Router()
        r.apps = ["safari": "Safari", "mail": "Mail", "notes": "Notes", "system settings": "System Settings",
                  "whatsapp": "WhatsApp", "textedit": "TextEdit", "calendar": "Calendar", "finder": "Finder"]
        let table: [(String, Route)] = [
            ("off", .off), ("Off.", .off), ("okay off", .off), ("OK, off.", .off), ("Turn off.", .off), ("switch off", .off),
            ("Hey Claude, turn off", .off), ("stop listening", .off), ("Goodbye.", .off), ("off please", .off),
            ("turn off the lights", .claude("turn off the lights")), ("lock", .claude("lock")), ("Lock the screen", .claude("Lock the screen")),
            ("Stop.", .stop), ("cancel", .stop), ("never mind", .stop), ("Hold on.", .stop), ("wait", .stop),
            ("scroll down", .scroll("down", 5)), ("Scroll down a bit.", .scroll("down", 2)), ("scroll up a lot", .scroll("up", 10)),
            ("scroll down please", .scroll("down", 5)), ("scroll down to the comments", .claude("scroll down to the comments")),
            ("new tab", .key("cmd+t")), ("Close tab.", .key("cmd+w")), ("go back", .key("cmd+[")), ("Refresh.", .key("cmd+r")),
            ("page down", .key("pagedown")), ("press enter", .key("return")), ("go to the top", .key("cmd+up")),
            ("open safari", .openApp("Safari")), ("Open the browser.", .openApp("Safari")), ("open mail", .openApp("Mail")),
            ("open settings", .openApp("System Settings")), ("Open TextEdit", .openApp("TextEdit")),
            ("open my emails from Sam", .claude("open my emails from Sam")), ("open zork", .claude("open zork")),
            ("volume up", .volume("up")), ("Mute.", .volume("mute")), ("unmute", .volume("unmute")),
            ("type hello world.", .type("hello world")), ("Type Dear Sir, thanks.", .type("Dear Sir, thanks")),
            ("what's the weather", .claude("what's the weather")), ("send an email to Sam", .claude("send an email to Sam")),
            ("um so open notes", .openApp("Notes")),
            ("camera off", .camera(false)), ("Turn on the camera.", .camera(true)), ("Take a photo.", .photo), ("take a selfie please", .photo),
            ("turn off the camera", .camera(false)), ("take a photo of my desk and send it to Sam", .claude("take a photo of my desk and send it to Sam")), ("okay new tab thanks", .key("cmd+t")),
        ]
        for (said, want) in table {
            var rr = r
            let got = rr.route(said)
            check(got == want, "route \"\(said)\" → \(got), want \(want)")
        }
        // Answers skip the fast lane (except off/stop).
        var ra = r; ra.awaitingAnswer = true
        check(ra.route("yes") == .claude("yes"), "yes while awaiting → claude")
        check(ra.route("new tab") == .claude("new tab"), "new tab while awaiting → claude")
        check(ra.route("off") == .off, "off while awaiting → off")
        check(ra.route("stop") == .stop, "stop while awaiting → stop")
        // "more" repeats a recent scroll only.
        var rs = r
        _ = rs.route("scroll down a bit")
        check(rs.route("a bit more") == .scroll("down", 2), "a bit more after scroll")
        var rs2 = r
        check(rs2.route("more") == .claude("more"), "more without scroll → claude")
        _ = rs2.route("scroll up")
        check(rs2.route("more", now: Date().addingTimeInterval(20)) == .claude("more"), "more after 20 s → claude")
        check(Router.normalise("Hey Claude, okay, um, open Safari please.") == "open safari", "normalise fillers")
        check(!table.contains { if case .claude = $0.1 { return false }; return $0.0.lowercased().contains("lock") }, "no lock in fast lane")

        // Whisper filter
        let drops = ["Thank you.", "[BLANK_AUDIO]", " you", "(music)", "Thanks for watching!", "", "Okay.", "...", "Bye."]
        for d in drops { check(Whisper.dropReason(Heard(text: d), awaitingAnswer: false) != nil, "drop \"\(d)\"") }
        check(Whisper.dropReason(Heard(text: "Okay."), awaitingAnswer: true) == nil, "keep okay when awaiting")
        check(Whisper.dropReason(Heard(text: "Off."), awaitingAnswer: false) == nil, "keep Off.")
        check(Whisper.dropReason(Heard(text: "open safari and search reed", noSpeech: [0.1], logprob: [-0.3]), awaitingAnswer: false) == nil, "keep normal")
        check(Whisper.dropReason(Heard(text: "blah", noSpeech: [0.8], logprob: [-1.2]), awaitingAnswer: false) != nil, "drop no-speech")
        check(Whisper.dropReason(Heard(text: "mumble", noSpeech: [0.1], logprob: [-1.6]), awaitingAnswer: false) != nil, "drop low logprob")
        check(Whisper.wav([0, 0.5, -0.5]).count == 44 + 6, "wav size")

        // VAD on synthetic audio
        func tone(_ ms: Int, _ amp: Float) -> [Float] { (0..<(ms * 16)).map { amp * sin(Float($0) * 0.2) } }
        func vadRun(_ s: [Float]) -> (Int, Int) {
            let v = VAD(); var ends = 0, kept = 0
            v.onEndpoint = { _, keep in ends += 1; if keep { kept += 1 } }
            var i = 0; while i + 320 <= s.count { v.feed(Array(s[i..<i + 320])); i += 320 }
            return (ends, kept)
        }
        let one = vadRun(tone(400, 0) + tone(1200, 0.2) + tone(400, 0) + tone(800, 0.2) + tone(1000, 0))
        check(one == (1, 1), "400 ms pause stays one utterance (got \(one))")
        let two = vadRun(tone(400, 0) + tone(800, 0.2) + tone(1500, 0) + tone(800, 0.2) + tone(1000, 0))
        check(two == (2, 2), "1.5 s gap splits into two (got \(two))")
        let click = vadRun(tone(400, 0) + tone(100, 0.3) + tone(1000, 0))
        check(click.1 == 0, "short click dropped (got \(click))")
        let quiet = vadRun(tone(3000, 0.004))
        check(quiet.0 == 0, "room noise ignored (got \(quiet))")

        // Teleprompter maths
        check(Teleprompter.dwell("Done.") == 4, "dwell min 4 s")
        check(abs(Teleprompter.dwell(Array(repeating: "w", count: 25).joined(separator: " ")) - 12) < 0.01, "dwell 25 words = 12 s")
        check(Teleprompter.lineTime("a b") == 1.8, "line time min")
        let font = NSFont.systemFont(ofSize: 28, weight: .semibold)
        let lines = Teleprompter.split("Opened Reed and searched lab jobs in London. Three new QC analyst roles were posted today, want me to open the first one?", font: font, width: 560)
        check(lines.count >= 3 && lines.allSatisfy { !$0.isEmpty }, "split long reply into lines (\(lines.count))")
        check(Teleprompter.split("Done.", font: font, width: 560) == ["Done."], "short reply one line")

        // Screenshot coordinate mapping
        let retina = Shot(origin: .zero, scale: 1280.0 / 1512.0)
        let p = Eyes.toGlobal(x: 640, y: 400, shot: retina)
        check(abs(p.x - 756) < 0.5 && abs(p.y - 472.5) < 0.5, "map retina centre (\(p))")
        let ext = Shot(origin: CGPoint(x: -1920, y: 0), scale: 1280.0 / 1920.0)
        let q = Eyes.toGlobal(x: 1280, y: 0, shot: ext)
        check(abs(q.x - 0) < 0.5 && q.y == 0, "map external display at x=-1920 (\(q))")
        check(Eyes.fit(2560, 1440) == (1280, 720), "downscale 2560→1280")
        check(Eyes.fit(1024, 768) == (1024, 768), "no upscale")

        // Keys and gate
        check(Hands.parseCombo("cmd+shift+t").map { $0.0 == 17 && $0.1.contains(.maskShift) } == true, "parse cmd+shift+t")
        check(Hands.parseCombo("return")?.0 == 36, "parse return")
        check(Hands.parseCombo("cmd+banana") == nil, "reject unknown key")
        let h = Hands()
        Shared.s.lastHeard = "open my messages"
        check(h.gateBlocks("Send"), "gate blocks Send without yes")
        check(h.gateBlocks("Delete"), "gate blocks Delete")
        check(!h.gateBlocks("Search"), "gate allows Search")
        check(!h.gateBlocks("Sender details"), "gate allows Sender details")
        Shared.s.lastHeard = "Yes."
        check(!h.gateBlocks("Send"), "gate allows Send after yes")
        Shared.s.lastHeard = ""

        // MCP tool list
        check(MCPRelay.tools.count == 7, "seven MCP tools")
        check(JSONSerialization.isValidJSONObject(["tools": MCPRelay.tools]), "tool schemas are valid JSON")

        print("\(passes) passed, \(fails) failed")
        return fails == 0 ? 0 : 1
    }
}
