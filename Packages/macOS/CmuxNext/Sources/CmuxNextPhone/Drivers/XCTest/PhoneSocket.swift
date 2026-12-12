import CmuxNextCompat
public import Foundation

/// A blocking stream socket (a usbmuxd pipe or a TCP connection through the CoreDevice tunnel) with whole-buffer
/// reads and writes and a receive deadline. Its calls block: run them on a ``CmuxNextWakeups/BackgroundWork`` lane,
/// never on the main thread or the cooperative pool. One caller at a time uses a socket (the driver's pool hands
/// each to one request); `close()` may come from anywhere.
public final class PhoneSocket: Sendable {
    private let descriptor: Mutex<Int32>

    init(fd: Int32) {
        descriptor = Mutex(fd)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close() }

    public static func unix(_ path: String) throws -> PhoneSocket {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(fd)
            throw POSIXError(.init(rawValue: code) ?? .ECONNREFUSED)
        }
        return PhoneSocket(fd: fd)
    }

    /// A TCP connection to `host` (an IPv6 or IPv4 literal) and `port`, failing after `timeout` seconds.
    public static func tcp(host: String, port: UInt16, timeout: TimeInterval = 5) throws -> PhoneSocket {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else { throw POSIXError(.EINVAL) }
        defer { freeaddrinfo(info) }
        let fd = socket(first.pointee.ai_family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var failure: Int32 = 0
        if Darwin.connect(fd, first.pointee.ai_addr, first.pointee.ai_addrlen) != 0 {
            failure = errno
            if failure == EINPROGRESS {
                var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if poll(&poller, 1, Int32(timeout * 1000)) == 1 {
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length)
                } else {
                    failure = ETIMEDOUT
                }
            }
        }
        guard failure == 0 else {
            Darwin.close(fd)
            throw POSIXError(.init(rawValue: failure) ?? .ECONNREFUSED)
        }
        _ = fcntl(fd, F_SETFL, flags)
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        return PhoneSocket(fd: fd)
    }

    /// Reads and writes fail with ETIMEDOUT when nothing moves for `seconds`.
    public func setReceiveTimeout(_ seconds: TimeInterval) {
        var value = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(currentFD(), SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(currentFD(), SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    public func write(_ data: Data) throws {
        let fd = currentFD()
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var sent = 0
            while sent < buffer.count {
                let n = blockingWrite(fd, base + sent, buffer.count - sent)
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN { throw POSIXError(.ETIMEDOUT) }
                guard n > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EPIPE) }
                sent += n
            }
        }
    }

    public func read(exactly count: Int) throws -> Data {
        let fd = currentFD()
        var data = Data(count: count)
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return blockingRead(fd, base + got, count - got)
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { throw POSIXError(.ETIMEDOUT) }
            guard n > 0 else { throw n == 0 ? POSIXError(.ECONNRESET) : POSIXError(.init(rawValue: errno) ?? .EIO) }
            got += n
        }
        return data
    }

    public func close() {
        let old = descriptor.withLock { fd -> Int32 in
            let old = fd
            fd = -1
            return old
        }
        if old >= 0 { Darwin.close(old) }
    }

    private func currentFD() -> Int32 { descriptor.withLock { $0 } }
}
