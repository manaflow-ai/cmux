@testable import CmuxVNCWebRTC
import CoreVideo
import Foundation
import Testing

/// cmux#66083: what the screen-share viewer path keeps when nothing drains it.
/// Each test pushes 10k frames with no consumer and checks the retained amount stays bounded.
struct ScreenShareBoundsTests {
    static let frames = 10_000

    @Test func rfbInboxStopsAtItsByteCapWithNoReader() {
        let chunk = Data(count: 64 << 10)
        let inbox = RFBInbox(cap: 1 << 20)
        var accepted = 0
        for _ in 0 ..< Self.frames where inbox.push(chunk) { accepted += 1 }
        #expect(inbox.queuedBytes <= inbox.cap)
        #expect(accepted <= inbox.cap / chunk.count)
        #expect(inbox.didOverflow)
    }

    @Test func rfbInboxDeliversQueuedBytesThenEnds() async {
        let inbox = RFBInbox(cap: 4)
        #expect(inbox.push(Data([1, 2])))
        #expect(!inbox.push(Data([3, 4, 5])))
        var reader = inbox.stream.makeAsyncIterator()
        #expect(await reader.next() == Data([1, 2]))
        #expect(await reader.next() == nil)
    }

    @Test func rfbInboxThatIsDrainedNeverOverflows() async {
        let chunk = Data(count: 64 << 10)
        let inbox = RFBInbox(cap: 1 << 20)
        var reader = inbox.stream.makeAsyncIterator()
        for _ in 0 ..< Self.frames {
            #expect(inbox.push(chunk))
            if let next = await reader.next() { inbox.consumed(next) }
        }
        #expect(inbox.queuedBytes == 0)
        #expect(!inbox.didOverflow)
    }

    @Test func frameTicksScheduleOneHopForManyFrames() {
        let ticks = FrameTicks()
        var hops = 0
        for _ in 0 ..< Self.frames where ticks.tick() { hops += 1 }
        #expect(hops == 1)
        #expect(ticks.take() == Self.frames)
        #expect(ticks.tick())
        #expect(ticks.take() == 1)
    }

    @Test func framePoolHoldsAtMostItsLimit() throws {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: 16, kCVPixelBufferHeightKey as String: 16,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var created: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created)
        let pool = try #require(created)
        var held: [CVPixelBuffer] = []
        for _ in 0 ..< Self.frames {
            if let buffer = pooledPixelBuffer(pool, limit: framePoolLimit) { held.append(buffer) }
        }
        #expect(held.count <= framePoolLimit)
        #expect(!held.isEmpty)
        held.removeAll()
        #expect(pooledPixelBuffer(pool, limit: framePoolLimit) != nil)
    }
}
