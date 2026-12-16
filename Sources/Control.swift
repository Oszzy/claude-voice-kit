// Unix-socket control channel: newline-delimited JSON. The app serves; CLI modes and the MCP relay connect.
import Foundation

final class ControlServer {
    typealias Reply = ([String: Any]) -> Void
    var handler: (([String: Any], @escaping Reply) -> Void)?
    private var fd: Int32 = -1

    func start() {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        unlink(sockPath)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { log("socket() failed"); return }
        var addr = ControlServer.address()
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { log("bind() failed: \(errno)"); return }
        chmod(sockPath, 0o600)
        listen(fd, 16)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR { continue }; break }
                DispatchQueue.global().async { self.serve(c) }
            }
        }
        log("control socket ready")
    }

    func stop() { if fd >= 0 { close(fd); fd = -1 }; unlink(sockPath) }

    private func serve(_ c: Int32) {
        guard let line = ControlServer.readLine(c), let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { close(c); return }
        let done = DispatchSemaphore(value: 0)
        var sent = false
        let lock = NSLock()
        handler?(req) { resp in
            lock.lock(); defer { lock.unlock() }
            guard !sent else { return }
            sent = true
            ControlServer.writeAll(c, jsonLine(resp))
            done.signal()
        }
        _ = done.wait(timeout: .now() + 600)
        close(c)
    }

    static func address() -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in bytes.prefix(p.count - 1).enumerated() { p[i] = UInt8(bitPattern: b) }
        }
        return addr
    }

    static func readLine(_ c: Int32) -> Data? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(c, &buf, buf.count)
            if n <= 0 { return data.isEmpty ? nil : data }
            data.append(buf, count: n)
            if let nl = data.firstIndex(of: 0x0A) { return data.subdata(in: data.startIndex..<nl) }
        }
    }

    static func writeAll(_ c: Int32, _ d: Data) {
        d.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let n = write(c, p.baseAddress! + off, p.count - off)
                if n <= 0 { break }
                off += n
            }
        }
    }

    /// Client: one request, one reply. Returns nil if the app isn't running.
    static func request(_ o: [String: Any], timeout: Int = 600) -> [String: Any]? {
        let c = socket(AF_UNIX, SOCK_STREAM, 0)
        guard c >= 0 else { return nil }
        defer { close(c) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = address()
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { return nil }
        writeAll(c, jsonLine(o))
        guard let line = readLine(c) else { return nil }
        return try? JSONSerialization.jsonObject(with: line) as? [String: Any]
    }
}
