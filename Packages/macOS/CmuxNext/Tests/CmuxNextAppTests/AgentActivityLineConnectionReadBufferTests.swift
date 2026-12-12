@testable import CmuxNextAgentActivity
import Darwin
import Foundation
import Testing

/// A long-lived agent-activity connection makes one receive buffer and reads every event into it.
/// It used to zero-fill a fresh 1 MiB array per read: with 25 chats streaming that bzero and mmap
/// were most of the main process's `cmux.agent-activity.socket` queue time.
struct AgentActivityLineConnectionReadBufferTests {
    @Test func manyReadsShareOneBufferAndKeepEveryLine() async throws {
        let lines = (0..<40).map { "{\"n\":\($0),\"pad\":\"\(String(repeating: "x", count: $0 * 37))\"}" }
        let server = try WritingServer(chunks: lines.map { Data(($0 + "\n").utf8) })
        defer { server.close() }
        let connection = AgentActivityLineConnection(path: server.path)
        let got = await withCheckedContinuation { (done: CheckedContinuation<[String], Never>) in
            let seen = Collected<String>()
            connection.start(send: Data("{}\n".utf8), onLine: { seen.add(String(decoding: $0, as: UTF8.self)) },
                             onClose: { done.resume(returning: seen.all()) })
        }
        #expect(got == lines)
        let stats = connection.readBufferStats()
        #expect(stats.reads > 2, "the server's separate writes should take several reads (took \(stats.reads))")
        #expect(stats.made == 1, "\(stats.reads) reads made \(stats.made) receive buffers")
    }

    @Test func rawChunksStayIntactAfterTheBufferIsReused() async throws {
        let chunks = (0..<12).map { Data(repeating: UInt8(65 + $0), count: 3000 + $0) }
        let server = try WritingServer(chunks: chunks)
        defer { server.close() }
        let connection = AgentActivityLineConnection(path: server.path, readLimit: 4096)
        let got = await withCheckedContinuation { (done: CheckedContinuation<[Data], Never>) in
            let seen = Collected<Data>()
            connection.startBytes(send: Data("{}\n".utf8), onBytes: {
                seen.add($0)
                connection.resumeBytes()
            }, onClose: { done.resume(returning: seen.all()) })
        }
        // Every delivered chunk is its own copy: a later read into the shared buffer changes none.
        #expect(got.reduce(Data(), +) == chunks.reduce(Data(), +))
        #expect(connection.readBufferStats().made == 1)
    }
}

private nonisolated final class Collected<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func add(_ value: Value) { lock.withLock { values.append(value) } }
    func all() -> [Value] { lock.withLock { values } }
}

/// A unix socket that accepts one connection, sends each chunk as its own write a moment apart
/// (so they arrive as separate reads), then closes it.
private nonisolated final class WritingServer: @unchecked Sendable {
    let path: String
    private let descriptor: Int32

    init(chunks: [Data]) throws {
        path = NSTemporaryDirectory() + "readbuf-\(UUID().uuidString.prefix(8)).sock"
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8.prefix(buffer.count - 1))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard descriptor >= 0, bound == 0, listen(descriptor, 4) == 0 else {
            throw POSIXError(.EADDRNOTAVAIL)
        }
        let listener = descriptor
        Thread.detachNewThread {
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else { return }
            for chunk in chunks {
                chunk.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let sent = send(peer, bytes.baseAddress! + offset, bytes.count - offset, 0)
                        if sent <= 0 { return }
                        offset += sent
                    }
                }
                usleep(5_000)
            }
            Darwin.close(peer)
        }
    }

    func close() {
        Darwin.close(descriptor)
        unlink(path)
    }
}
