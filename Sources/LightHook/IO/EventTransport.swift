import Foundation
import LightEvents

enum EventTransport {
    static func post(_ event: RawIncomingEvent) -> String {
        let env = ProcessInfo.processInfo.environment
        let port = env["LIGHT_PORT"].flatMap(Int.init) ?? Int(EventEndpoint.defaultPort)
        guard (1...65535).contains(port) else { return "invalid_port" }
        guard let body = try? JSONEncoder().encode(event) else { return "encode_error" }
        guard body.count <= EventEndpoint.maxBodyBytes else { return "payload_too_large" }

        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return "socket_error" }
        defer { close(sock) }

        var noSigPipe: Int32 = 1
        guard setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return "socket_error"
        }
        var tv = timeval(tv_sec: 0, tv_usec: 800_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return "unavailable" }

        let header = "POST /event HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var req = Data(header.utf8)
        req.append(body)

        let sent = req.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            var total = 0
            while total < rawBuf.count {
                let n = send(sock, base.advanced(by: total), rawBuf.count - total, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        guard sent else { return "send_error" }

        var respBuf = [UInt8](repeating: 0, count: 1024)
        let n = recv(sock, &respBuf, respBuf.count, 0)
        if n <= 0 { return "timeout" }
        let resp = String(decoding: respBuf[0..<n], as: UTF8.self)
        if let firstLine = resp.split(separator: "\r\n", maxSplits: 1).first {
            let parts = firstLine.split(separator: " ")
            if parts.count >= 2 { return "http_\(parts[1])" }
        }
        return "ok"
    }
}
