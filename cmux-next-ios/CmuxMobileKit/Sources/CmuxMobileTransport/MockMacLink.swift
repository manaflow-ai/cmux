import Foundation

// Test and DEBUG-demo only: never compiled into a Production build.
#if DEBUG

/// An in-process link for previews and UI verification. `echo` channels echo;
/// other services answer through `responder`.
public final class MockMacLink: MacLink, @unchecked Sendable {
    public let transport: TransportKind
    public let states: AsyncStream<LinkState>
    private let stateContinuation: AsyncStream<LinkState>.Continuation
    private let responder: @Sendable (String, Data) -> [Data]
    private let lock = NSLock()
    private var nextChannel: UInt32 = 1

    public init(transport: TransportKind = .webRTC, responder: @escaping @Sendable (String, Data) -> [Data] = { _, data in [data] }) {
        self.transport = transport
        self.responder = responder
        (states, stateContinuation) = AsyncStream.makeStream()
        stateContinuation.yield(.connected(transport, .direct, rttMillis: 12))
    }

    public func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let id = lock.withLock { () -> UInt32 in
            defer { nextChannel += 2 }
            return nextChannel
        }
        return MockChannel(id: id, service: service, responder: responder)
    }

    public func ping() async throws -> UInt32 { 12 }

    public var connectedPath: LinkPathKind? { .direct }

    private var reading: LinkReading?
    /// What ``linkReading`` returns (nil until set): a test's stand-in for the Rust link's report.
    public func setReading(_ reading: LinkReading?) { lock.withLock { self.reading = reading } }
    public var linkReading: LinkReading? { lock.withLock { reading } }

    public func close() async {
        stateContinuation.yield(.disconnected(reason: "closed"))
        stateContinuation.finish()
    }
}

final class MockChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32
    private let service: String
    private let responder: @Sendable (String, Data) -> [Data]
    private let inbox: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(id: UInt32, service: String, responder: @escaping @Sendable (String, Data) -> [Data]) {
        self.id = id
        self.service = service
        self.responder = responder
        (inbox, continuation) = AsyncStream.makeStream()
        iterator = inbox.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {
        // The `chief` service is the daemon's line protocol, which answers a connection's lines one at
        // a time: a write of several (`DaemonClient.requests`) gets each line's replies, in order. Any
        // other service's responder sees each write whole, as its tests expect.
        let pieces = service == "chief" ? Self.lines(data) : [data]
        for piece in pieces {
            for reply in responder(service, piece) { continuation.yield(reply) }
        }
    }

    /// `data` cut after each newline, each piece keeping its newline; a last piece without one as it is.
    static func lines(_ data: Data) -> [Data] {
        var pieces: [Data] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A).map { data.index(after: $0) } ?? data.endIndex
            pieces.append(Data(data[start..<end]))
            start = end
        }
        return pieces
    }

    func receive() async throws -> Data? {
        await iterator.next()
    }

    func close(code: String, reason: String) async {
        continuation.finish()
    }
}
#endif
