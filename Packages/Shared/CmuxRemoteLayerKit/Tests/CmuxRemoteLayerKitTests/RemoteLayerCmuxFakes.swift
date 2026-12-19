import Darwin
import Foundation
import os

/// A stand-in for cmux's control socket: a Unix listener that takes one connection at a time, reads one request line,
/// writes the lines `reply` gives for it and hangs up. It counts the connections it took, so a test can tell a call
/// that never reached cmux from one cmux refused.
final class FakeControlSocket: Sendable {
    let path: String
    private let fd: Int32
    private let reply: @Sendable (String) -> [String]

    private struct State: Sendable {
        var connections = 0
        var requests: [String] = []
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// How many connections it took so far.
    var connections: Int { state.withLock { $0.connections } }
    /// The request line of each connection, in order.
    var requests: [String] { state.withLock { $0.requests } }

    init(reply: @escaping @Sendable (String) -> [String]) throws {
        // Short: the path must fit sockaddr_un (103 bytes), which a temporary directory's may not.
        let path = "/tmp/rlc-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        self.path = path
        self.reply = reply
        fd = try Self.socket(at: path) { fd, address, size in
            Darwin.bind(fd, address, size) == 0 && Darwin.listen(fd, 8) == 0
        }
        let thread = Thread { [self] in serve() }
        thread.name = "fake-control-socket"
        thread.start()
    }

    /// Stops serving and removes the socket file.
    func close() {
        state.withLock { $0.stopped = true }
        // The serving thread waits in accept: one connection lets it see it is done.
        if let wake = try? Self.socket(at: path, { fd, address, size in Darwin.connect(fd, address, size) == 0 }) {
            Darwin.close(wake)
        }
        unlink(path)
    }

    private func serve() {
        while true { // test: a blocking accept per pass, until close()
            let client = Darwin.accept(fd, nil, nil)
            if state.withLock({ $0.stopped }) || client < 0 {
                if client >= 0 { Darwin.close(client) }
                Darwin.close(fd)
                return
            }
            var on: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            state.withLock { $0.connections += 1 }
            let request = Self.readLine(client)
            state.withLock { $0.requests.append(request) }
            for line in reply(request) {
                let bytes = Array((line + "\n").utf8)
                _ = bytes.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
            }
            Darwin.close(client)
        }
    }

    private static func readLine(_ fd: Int32) -> String {
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !bytes.contains(0x0A) {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { break }
            bytes.append(contentsOf: chunk[0..<count])
        }
        return String(decoding: bytes.prefix { $0 != 0x0A }, as: UTF8.self)
    }

    private static func socket(at path: String, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard fd >= 0, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            if fd >= 0 { Darwin.close(fd) }
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let done = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard done else {
            Darwin.close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        return fd
    }
}

/// A stand-in for the `cmux` command line: a shell script in a directory of its own.
struct FakeCLI {
    let path: String
    private let directory: URL

    /// A script whose body is `body` (after `#!/bin/sh`).
    init(_ body: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rlc-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("cmux")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        path = file.path
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
