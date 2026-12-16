// `ClaudeVoice --mcp`: a thin stdio MCP server for Claude Code. It forwards every tool call to the
// running app over the control socket, so only Claude Voice.app needs the macOS permissions.
import Foundation

enum MCPRelay {
    static let tools: [[String: Any]] = [
        ["name": "see",
         "description": "List the front window's controls and text as ids (e1, e2…) with positions. Call first. Set screenshot:true only when the list doesn't show what you need; then click by x,y in the screenshot's pixels.",
         "inputSchema": ["type": "object", "properties": ["screenshot": ["type": "boolean", "description": "Also return a 1280px screenshot"]]]],
        ["name": "click",
         "description": "Click an element by id from the last see, or x,y pixels in the last screenshot. Send/Post/Pay/Delete-like buttons need his spoken yes first.",
         "inputSchema": ["type": "object", "properties": [
            "id": ["type": "string"], "x": ["type": "number"], "y": ["type": "number"],
            "button": ["type": "string", "enum": ["left", "right"]], "double": ["type": "boolean"]]]],
        ["name": "type",
         "description": "Type text into the focused field, or into element id. submit:true presses Return after.",
         "inputSchema": ["type": "object", "properties": ["text": ["type": "string"], "id": ["type": "string"], "submit": ["type": "boolean"]], "required": ["text"]]],
        ["name": "key",
         "description": "Press a key or shortcut, e.g. cmd+t, cmd+shift+t, return, escape, pagedown, cmd+l.",
         "inputSchema": ["type": "object", "properties": ["combo": ["type": "string"]], "required": ["combo"]]],
        ["name": "scroll",
         "description": "Scroll the front window (or element id). amount 1-20, each unit is 3 lines.",
         "inputSchema": ["type": "object", "properties": [
            "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
            "amount": ["type": "integer"], "id": ["type": "string"]], "required": ["direction"]]],
        ["name": "camera",
         "description": "Take a photo of him with the Mac's camera and look at it. save:true also saves it to ~/Pictures/Claude Voice (only when he asks for a photo).",
         "inputSchema": ["type": "object", "properties": ["save": ["type": "boolean"]]]],
        ["name": "open",
         "description": "Open an app by name, a URL (https://…, mailto:…) or a file path.",
         "inputSchema": ["type": "object", "properties": ["target": ["type": "string"]], "required": ["target"]]],
    ]

    static func run() -> Never {
        let out = FileHandle.standardOutput
        func send(_ o: [String: Any]) { out.write(jsonLine(o)) }
        while let line = readLine(strippingNewline: true) {
            guard let d = line.data(using: .utf8), let req = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            let method = req["method"] as? String ?? ""
            guard let id = req["id"] else { continue }   // notifications need no reply
            let params = req["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                send(["jsonrpc": "2.0", "id": id, "result": [
                    "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                    "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "mac", "version": "1.0"]]])
            case "ping":
                send(["jsonrpc": "2.0", "id": id, "result": [:]])
            case "tools/list":
                send(["jsonrpc": "2.0", "id": id, "result": ["tools": tools]])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                var result: [String: Any]
                if let r = ControlServer.request(["op": "tool", "name": name, "args": args], timeout: 120) {
                    result = ["content": r["content"] as? [[String: Any]] ?? [], "isError": !(r["ok"] as? Bool ?? false)]
                } else {
                    result = ["content": [["type": "text", "text": "Claude Voice app not running."]], "isError": true]
                }
                send(["jsonrpc": "2.0", "id": id, "result": result])
            default:
                send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
            }
        }
        exit(0)
    }
}
