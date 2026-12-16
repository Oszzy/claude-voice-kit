// Claude Voice — modes:
//   (no args)                 menu-bar app
//   --mcp                     stdio MCP relay for Claude Code (tools: see, click, type, key, scroll, open)
//   on | off | --status       control the running app
//   ask "<text>"              send a typed request as if spoken; prints the reply
//   --tool <name> '<json>'    call a screen tool through the running app
//   --wav <file>              run the speech pipeline on a WAV file (needs whisper-server)
//   --selftest                pure-logic tests
import AppKit

let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn") && $0 != "--verbose" }

func printJSON(_ o: Any) {
    if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]), let s = String(data: d, encoding: .utf8) { print(s) }
}

func needApp(_ r: [String: Any]?) -> [String: Any] {
    guard let r else { FileHandle.standardError.write("Claude Voice app is not running.\n".data(using: .utf8)!); exit(2) }
    return r
}

switch args.first {
case "--mcp":
    MCPRelay.run()
case "--selftest":
    exit(SelfTest.run())
case "on", "off":
    printJSON(needApp(ControlServer.request(["op": args[0]], timeout: 30)))
case "--status":
    printJSON(needApp(ControlServer.request(["op": "status"], timeout: 10)))
case "ask":
    let t0 = Date()
    let r = needApp(ControlServer.request(["op": "ask", "text": args.dropFirst().joined(separator: " ")], timeout: 300))
    print("\(r["reply"] as? String ?? "?")   [\(ms(since: t0)) ms]")
case "--tool":
    guard args.count >= 2 else { print("usage: --tool <name> '<json>'"); exit(1) }
    let a = args.count > 2 ? ((try? JSONSerialization.jsonObject(with: Data(args[2].utf8))) as? [String: Any] ?? [:]) : [:]
    let t0 = Date()
    let r = needApp(ControlServer.request(["op": "tool", "name": args[1], "args": a], timeout: 120))
    for c in r["content"] as? [[String: Any]] ?? [] {
        if c["type"] as? String == "image" { print("[image \(((c["data"] as? String) ?? "").count) base64 chars, \(c["mimeType"] ?? "")]") }
        else { print(c["text"] as? String ?? "") }
    }
    print("ok=\(r["ok"] as? Bool ?? false)  \(ms(since: t0)) ms")
case "--wav":
    guard args.count >= 2 else { print("usage: --wav <file>"); exit(1) }
    let w = Whisper()
    guard w.healthy(timeout: 1) else { print("whisper-server is not running on :8178"); exit(2) }
    let ear = Ear(whisper: w)
    var router = Router(); router.indexApps()
    var count = 0
    ear.onUtterance = { t, took in
        count += 1
        print("utterance \(count): \"\(t)\"  route=\(router.route(t))  endpoint→text \(took) ms")
    }
    ear.onDropped = { print("dropped (see log for reason)") }
    Thread.detachNewThread {
        do { try ear.feedFile(args[1]) } catch { print("can't read \(args[1]): \(error)"); exit(1) }
        Thread.sleep(forTimeInterval: 3)
        DispatchQueue.main.async { print("utterances: \(count)"); exit(0) }
    }
    RunLoop.main.run()
default:
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
