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
    /// The link's round trip and bandwidth, shared by its channels (nil: replies come at once).
    private let wire: MockWire?

    /// A link with a round trip and a bandwidth (a relay over cellular): each reply lands a round
    /// trip after its request at the earliest, and after the replies before it have crossed at
    /// `bytesPerSecond`, one after another, as on one link.
    public struct Shape: Sendable {
        public var roundTrip: Duration
        public var bytesPerSecond: Double

        public init(roundTrip: Duration, bytesPerSecond: Double) {
            self.roundTrip = roundTrip
            self.bytesPerSecond = bytesPerSecond
        }
    }

    public init(transport: TransportKind = .webRTC, shape: Shape? = nil,
                responder: @escaping @Sendable (String, Data) -> [Data] = { _, data in [data] }) {
        self.transport = transport
        self.responder = responder
        wire = shape.map(MockWire.init)
        (states, stateContinuation) = AsyncStream.makeStream()
        stateContinuation.yield(.connected(transport, .direct, rttMillis: 12))
    }

    public func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let id = lock.withLock { () -> UInt32 in
            defer { nextChannel += 2 }
            return nextChannel
        }
        return MockChannel(id: id, service: service, responder: responder, wire: wire)
    }

    public func ping() async throws -> UInt32 { 12 }

    public var connectedPath: LinkPathKind? { .direct }

    private var reading: LinkReading?
    /// What ``linkReading`` returns (nil until set): a test's stand-in for the Rust link's report.
    public func setReading(_ reading: LinkReading?) { lock.withLock { self.reading = reading } }
    public var linkReading: LinkReading? { lock.withLock { reading } }

    private var proofSamples: [LinkProofSample] = []
    /// What ``takeLinkProof()`` hands out next, oldest first (nil once empty): a test's stand-in
    /// for what the Rust link measured.
    public func queueLinkProof(_ sample: LinkProofSample) { lock.withLock { proofSamples.append(sample) } }
    public func takeLinkProof() -> LinkProofSample? {
        lock.withLock { proofSamples.isEmpty ? nil : proofSamples.removeFirst() }
    }

    public func close() async {
        stateContinuation.yield(.disconnected(reason: "closed"))
        stateContinuation.finish()
    }
}

/// The time a ``MockMacLink/Shape`` link takes: when each reply lands, one after another.
final class MockWire: @unchecked Sendable {
    let shape: MockMacLink.Shape
    private let lock = NSLock()
    private let clock = ContinuousClock()
    /// When the last reply finished crossing.
    private var freeAt: ContinuousClock.Instant
    /// The delivery before the next one: replies land in the order they crossed.
    private var last: Task<Void, Never>?

    init(_ shape: MockMacLink.Shape) {
        self.shape = shape
        freeAt = clock.now
    }

    /// Delivers `reply` when it has crossed: a round trip after now at the earliest, then its bytes
    /// at the link's rate after the replies before it.
    func deliver(_ reply: Data, _ yield: @escaping @Sendable (Data) -> Void) {
        let crossing = Duration.seconds(Double(reply.count) / shape.bytesPerSecond)
        let clock = clock
        lock.withLock {
            let start = max(clock.now + shape.roundTrip, freeAt)
            freeAt = start + crossing
            let arrives = freeAt
            let before = last
            last = Task {
                await before?.value
                try? await clock.sleep(until: arrives) // test transport: the link's own latency, not a synchronization
                yield(reply)
            }
        }
    }
}

final class MockChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32
    private let service: String
    private let responder: @Sendable (String, Data) -> [Data]
    private let wire: MockWire?
    private let inbox: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(id: UInt32, service: String, responder: @escaping @Sendable (String, Data) -> [Data], wire: MockWire? = nil) {
        self.id = id
        self.service = service
        self.responder = responder
        self.wire = wire
        (inbox, continuation) = AsyncStream.makeStream()
        iterator = inbox.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {
        let replies = responder(service, data)
        guard let wire else {
            for reply in replies { continuation.yield(reply) }
            return
        }
        let continuation = continuation
        for reply in replies { wire.deliver(reply) { continuation.yield($0) } }
    }

    func receive() async throws -> Data? {
        await iterator.next()
    }

    func close(code: String, reason: String) async {
        continuation.finish()
    }
}
#endif
