import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import CmuxNextPhone

/// The frame header on the worker's live frame socket (IPhoneLiveFrameHeader.swift).
@Suite struct IPhoneLiveFrameHeaderTests {
    static func header(width: UInt32 = 1290, height: UInt32 = 2796, format: UInt32 = IPhoneLiveFrameHeader.bgra,
                       row: UInt32? = nil, payload: UInt32? = nil) -> Data {
        let row = row ?? width * 4
        return IPhoneLiveFrameHeader.encode(width: width, height: height, format: format, bytesPerRow: row,
                                            payloadLength: payload ?? row * height, sequence: 7, hostTimeNanoseconds: 123_456_789)
    }

    @Test func aValidHeaderReads() throws {
        let header = try #require(IPhoneLiveFrameHeader(Self.header(row: 5184)))
        #expect(header.width == 1290 && header.height == 2796)
        #expect(header.bytesPerRow == 5184 && header.payloadLength == 5184 * 2796)
        #expect(header.sequence == 7 && header.hostTimeNanoseconds == 123_456_789)
        // A slice of a longer buffer (Network hands slices) reads the same.
        let longer = Data([0, 0]) + Self.header(row: 5184)
        #expect(IPhoneLiveFrameHeader(longer.dropFirst(2)) == header)
    }

    @Test func anythingElseIsRefused() {
        var wrongMagic = Self.header()
        wrongMagic[0] = UInt8(ascii: "X")
        #expect(IPhoneLiveFrameHeader(wrongMagic) == nil)
        #expect(IPhoneLiveFrameHeader(Self.header().prefix(39)) == nil, "short")
        #expect(IPhoneLiveFrameHeader(Self.header(payload: 1290 * 4 * 2796 - 1)) == nil, "payload is not the rows")
        #expect(IPhoneLiveFrameHeader(Self.header(row: 1290 * 4 - 4)) == nil, "rows shorter than the width")
        #expect(IPhoneLiveFrameHeader(Self.header(row: 1290 * 4 + 1024)) == nil, "rows padded too far")
        #expect(IPhoneLiveFrameHeader(Self.header(width: 9000, height: 100)) == nil, "oversized")
        #expect(IPhoneLiveFrameHeader(Self.header(width: 0, height: 100)) == nil, "empty")
        #expect(IPhoneLiveFrameHeader(Self.header(format: 0x3432_3076)) == nil, "another pixel format ('420v')")
    }
}

/// The phone pane's live stream (IPhoneLiveStream.swift) against a real loopback socket standing in for the worker's
/// frame server: the secret goes first, frames become samples of their size (the newest always arrives), stop()
/// closes the connection (which is what lets the worker stop the phone's capture), and the worker's end is reported.
@MainActor @Suite(.timeLimit(.minutes(1))) struct IPhoneLiveStreamTests {
    enum Event: Equatable, Sendable {
        case secret(String)
        case sample(width: Int, height: Int)
        case ended
        case serverSawEnd
    }

    static func frame(width: UInt32, height: UInt32, sequence: UInt64) -> Data {
        IPhoneLiveFrameHeader.encode(width: width, height: height, bytesPerRow: width * 4, payloadLength: width * 4 * height,
                                     sequence: sequence, hostTimeNanoseconds: 0) + Data(repeating: 0x7F, count: Int(width * 4 * height))
    }

    /// Starts a fake worker that reads the secret line, sends `frames` and then (when `close`) closes its side.
    static func serve(_ frames: [Data], close: Bool, events: AsyncStream<Event>.Continuation) async throws -> (LoopbackListener, UInt16) {
        var server: LoopbackListener?
        let port: UInt16 = try await withCheckedThrowingContinuation { ready in
            do {
                server = try LoopbackListener(ready: { ready.resume(with: $0) }, accept: { connection in
                    connection.start(ended: {})
                    connection.receive(maximum: 64) { data, _ in
                        events.yield(.secret(String(decoding: data ?? Data(), as: UTF8.self)))
                        for frame in frames { connection.send(frame) }
                        if close { connection.send(Data()) { connection.cancel() } }
                        connection.receive(maximum: 64) { _, finished in if finished { events.yield(.serverSawEnd) } }
                    }
                })
            } catch {
                ready.resume(throwing: error)
            }
        }
        return (try #require(server), port)
    }

    /// One reader of a test's events for the whole test, off the main actor (the iterator never crosses
    /// isolation; `next(isolation:)` needs macOS 15).
    nonisolated final class EventReader: @unchecked Sendable { // crash-allow: one test awaits it at a time
        private var iterator: AsyncStream<Event>.Iterator
        init(_ events: AsyncStream<Event>) { iterator = events.makeAsyncIterator() }

        /// The events up to and including the first that `last` accepts.
        func until(_ last: @Sendable (Event) -> Bool) async -> [Event] {
            var seen: [Event] = []
            while let event = await iterator.next() {
                seen.append(event)
                if last(event) { break }
            }
            return seen
        }
    }

    static func watch(_ stream: IPhoneLiveStream, _ events: AsyncStream<Event>.Continuation) {
        stream.onSample = { sample in
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
            events.yield(.sample(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)))
        }
        stream.onEnd = { events.yield(.ended) }
    }

    @Test func framesBecomeSamplesUntilStopped() async throws {
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        let (server, port) = try await Self.serve([Self.frame(width: 6, height: 4, sequence: 1),
                                                   Self.frame(width: 4, height: 6, sequence: 2)], close: false, events: sink)
        defer { server.cancel() }
        let stream = IPhoneLiveStream(port: port, secret: "c0ffee")
        Self.watch(stream, sink)
        stream.start()
        let reader = EventReader(events)
        let seen = await reader.until { $0 == .sample(width: 4, height: 6) }
        #expect(seen.first == .secret("c0ffee\n"))
        #expect(!seen.contains(.ended))
        stream.stop()
        let after = await reader.until { $0 == .serverSawEnd || $0 == .ended }
        #expect(after.last == .serverSawEnd, "stop() closes the connection and reports no end of its own")
    }

    @Test func theWorkerEndingTheStreamIsReported() async throws {
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        let (server, port) = try await Self.serve([Self.frame(width: 2, height: 2, sequence: 1)], close: true, events: sink)
        defer { server.cancel() }
        let stream = IPhoneLiveStream(port: port, secret: "ab")
        Self.watch(stream, sink)
        stream.start()
        let reader = EventReader(events)
        let seen = await reader.until { $0 == .ended }
        #expect(seen.contains(.sample(width: 2, height: 2)))
    }

    @Test func aBadHeaderEndsTheStream() async throws {
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        var garbage = Self.frame(width: 2, height: 2, sequence: 1)
        garbage[0] = 0
        let (server, port) = try await Self.serve([garbage], close: false, events: sink)
        defer { server.cancel() }
        let stream = IPhoneLiveStream(port: port, secret: "ab")
        Self.watch(stream, sink)
        stream.start()
        let reader = EventReader(events)
        let seen = await reader.until { $0 == .ended }
        #expect(!seen.contains { if case .sample = $0 { true } else { false } })
    }
}
