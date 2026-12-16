// Claude Voice — shared paths, colours and the activity log.
import AppKit

let home = FileManager.default.homeDirectoryForCurrentUser
let supportDir = home.appendingPathComponent("Library/Application Support/ClaudeVoice")
let sockPath = supportDir.appendingPathComponent("ctl.sock").path
let logURL = supportDir.appendingPathComponent("activity.log")
let coral = NSColor(srgbRed: 0xD9/255, green: 0x77/255, blue: 0x57/255, alpha: 1)

private let logQueue = DispatchQueue(label: "claudevoice.log")
private let stamp: DateFormatter = {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
}()

func log(_ s: String) {
    let line = "\(stamp.string(from: Date()))  \(s)\n"
    logQueue.async {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }
    if CommandLine.arguments.contains("--verbose") { FileHandle.standardError.write(line.data(using: .utf8)!) }
}

func ms(since d: Date) -> Int { Int(Date().timeIntervalSince(d) * 1000) }

func jsonLine(_ o: Any) -> Data {
    var d = (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8)
    d.append(0x0A)
    return d
}
