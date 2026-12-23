import Darwin
import Foundation

/// The runner's socket server: one thread per connection, frames as in PROTOCOL.md. It listens only on the
/// addresses it is given: the phone's loopback (usbmuxd brings a USB-attached, paired Mac there) and the CoreDevice
/// tunnel address (only the paired Mac at the tunnel's other end has a route to it). Never on Wi-Fi. A token,
/// when set, must open every connection.
final class DriverServer: @unchecked Sendable {
    typealias Handler = (_ request: [String: Any]) -> DriverReply

    let port: UInt16
    let addresses: [String]
    private let token: String
    private let handler: Handler

    init(port: UInt16, addresses: [String], token: String, handler: @escaping Handler) {
        self.port = port
        self.addresses = addresses
        self.token = token
        self.handler = handler
    }

    func start() throws {
        for address in addresses {
            let fd = try listenSocket(address)
            Thread.detachNewThread { [self] in acceptLoop(fd) }
        }
    }

    private func listenSocket(_ address: String) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_PASSIVE
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &info) == 0, let first = info else {
            throw POSIXError(.EINVAL)
        }
        defer { freeaddrinfo(info) }
        let fd = socket(first.pointee.ai_family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        guard bind(fd, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0, listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(.init(rawValue: code) ?? .EADDRINUSE)
        }
        return fd
    }

    private func acceptLoop(_ listenFD: Int32) {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 { if errno == EINTR { continue }; return }
            var one: Int32 = 1
            setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [self] in serve(client) }
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var trusted = token.isEmpty
        while let body = readFrame(fd) {
            let reply: DriverReply
            if let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
                if !trusted {
                    guard request["cmd"] as? String == "hello", let given = request["token"] as? String,
                          constantTimeEqual(given, token) else {
                        _ = writeReply(fd, .failure("this connection is not from the Mac that started the driver", code: "unauthorized"))
                        return
                    }
                    trusted = true
                }
                reply = handler(request)
            } else {
                reply = .failure("the request is not a JSON object")
            }
            guard writeReply(fd, reply) else { return }
        }
    }

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func readFrame(_ fd: Int32) -> Data? {
        guard let header = readExactly(fd, 4) else { return nil }
        let length = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard length <= 16 << 20 else { return nil }
        return readExactly(fd, Int(length))
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            got += n
        }
        return data
    }

    private func writeReply(_ fd: Int32, _ reply: DriverReply) -> Bool {
        let json = (try? JSONSerialization.data(withJSONObject: reply.json)) ?? Data("{\"ok\":false}".utf8)
        var frame = Data()
        frame.append(contentsOf: withUnsafeBytes(of: UInt32(json.count).bigEndian, Array.init))
        frame.append(json)
        frame.append(contentsOf: withUnsafeBytes(of: UInt32(reply.payload.count).bigEndian, Array.init))
        frame.append(reply.payload)
        return frame.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let n = write(fd, buffer.baseAddress! + sent, buffer.count - sent)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

/// One answer: a JSON object (always with "ok") and an optional binary payload (a screenshot).
struct DriverReply {
    var json: [String: Any]
    var payload = Data()

    static func success(_ fields: [String: Any] = [:], payload: Data = Data()) -> DriverReply {
        var json = fields
        json["ok"] = true
        return DriverReply(json: json, payload: payload)
    }

    static func failure(_ message: String, code: String = "failed") -> DriverReply {
        DriverReply(json: ["ok": false, "error": message, "code": code])
    }
}
