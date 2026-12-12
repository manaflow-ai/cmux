import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import CmuxMobileBrowserStream

/// Real H.264 from VideoToolbox, framed as the Mac sends it (Annex-B, SPS and
/// PPS before each IDR), decoded by `BrowserVideoDecoder`.
@Suite(.timeLimit(.minutes(2))) struct DecoderTests {
    final class Collected: @unchecked Sendable {
        let lock = NSLock()
        var units: [Data] = []
        var shown: [BrowserVideoDecoder.Shown] = []
        var keyframeRequests = 0
    }

    static func encode(frames: Int, width: Int32, height: Int32) throws -> [Data] {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        let session = try #require(status == noErr ? created : nil)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let collected = Collected()
        for n in 0..<frames {
            var pixels: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &pixels)
            let buffer = try #require(pixels)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(40 + n * 20), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let properties: CFDictionary? = n == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: Int64(n), timescale: 30),
                                            duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { _, _, sample in
                guard let sample else { return }
                collected.lock.withLock { collected.units.append(Self.annexB(sample)) }
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        return collected.lock.withLock { collected.units }
    }

    /// AVCC sample to Annex-B, with the parameter sets in front of a keyframe.
    static func annexB(_ sample: CMSampleBuffer) -> Data {
        var out = Data()
        let start: [UInt8] = [0, 0, 0, 1]
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if keyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                                                                   parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let pointer { out.append(contentsOf: start); out.append(pointer, count: size) }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return out }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
        guard let pointer else { return out }
        let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= length {
            let nal = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            out.append(contentsOf: start)
            out.append(bytes + offset + 4, count: nal)
            offset += 4 + nal
        }
        return out
    }

    @Test(.timeLimit(.minutes(1))) func decodesTheMacsAnnexBAndSkipsToAKeyframe() async throws {
        let units = try Self.encode(frames: 6, width: 320, height: 240)
        try #require(units.count == 6)
        #expect(AnnexBAccessUnit(units[0]).isIDR && AnnexBAccessUnit(units[0]).sps != nil)
        let decoder = BrowserVideoDecoder()
        let collected = Collected()
        decoder.shown = { shown in collected.lock.withLock { collected.shown.append(shown) } }
        decoder.requestKeyframe = { collected.lock.withLock { collected.keyframeRequests += 1 } }
        // A P-frame before any keyframe is skipped.
        decoder.submit(frame: 9, accessUnit: units[1], keyframe: false, receivedMicros: 0, ageMicros: nil)
        for (n, unit) in units.enumerated() {
            decoder.submit(frame: UInt32(n), accessUnit: unit, keyframe: n == 0, receivedMicros: 0, ageMicros: 12_000)
        }
        for _ in 0..<200 where collected.lock.withLock({ collected.shown.count }) < 6 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = collected.lock.withLock { collected.shown }
        #expect(shown.map(\.frame) == [0, 1, 2, 3, 4, 5])
        #expect(shown.first?.width == 320 && shown.first?.height == 240)
        #expect(shown.allSatisfy { ($0.latencyMicros ?? 0) >= 12_000 })
    }

    /// The 2026-10-24 freeze class: a decoder whose session died (iOS
    /// invalidates it while the app is in the background) failed every frame,
    /// keyframes included, and asked for a keyframe forever. The next
    /// keyframe now starts a new session.
    @Test(.timeLimit(.minutes(1))) func aDeadSessionIsReplacedAtTheNextKeyframe() async throws {
        let units = try Self.encode(frames: 3, width: 320, height: 240)
        try #require(units.count == 3)
        let decoder = BrowserVideoDecoder()
        let collected = Collected()
        decoder.shown = { shown in collected.lock.withLock { collected.shown.append(shown) } }
        decoder.requestKeyframe = { collected.lock.withLock { collected.keyframeRequests += 1 } }
        decoder.submit(frame: 0, accessUnit: units[0], keyframe: true, receivedMicros: 0, ageMicros: nil)
        for _ in 0..<200 where collected.lock.withLock({ collected.shown.count }) < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(collected.lock.withLock { collected.shown.count } == 1)
        decoder.invalidateSessionForTesting()
        // The P-frame fails on the dead session and asks for a keyframe...
        decoder.submit(frame: 1, accessUnit: units[1], keyframe: false, receivedMicros: 0, ageMicros: nil)
        for _ in 0..<200 where collected.lock.withLock({ collected.keyframeRequests }) < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // ...and the keyframe that answers shows.
        decoder.submit(frame: 2, accessUnit: units[0], keyframe: true, receivedMicros: 0, ageMicros: nil)
        for _ in 0..<200 where collected.lock.withLock({ collected.shown.count }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = collected.lock.withLock { collected.shown.map(\.frame) }
        #expect(shown == [0, 2])
        #expect(collected.lock.withLock { collected.keyframeRequests } == 1)
    }

    /// TestFlight crash AN2IpAo8i1J9psM-5eqCAks: the stream clock reads 0 after
    /// the connection goes away mid-decode, earlier than the frame's arrival.
    /// The latency is unknown then, not an overflow trap.
    @Test func latencyIsNilWhenTheClockIsBehindTheArrival() {
        #expect(BrowserVideoDecoder.latencyMicros(age: 12_000, received: 5_000_000, done: 0) == nil)
        #expect(BrowserVideoDecoder.latencyMicros(age: .max, received: 0, done: 10) == nil)
        #expect(BrowserVideoDecoder.latencyMicros(age: nil, received: 0, done: 10) == nil)
        #expect(BrowserVideoDecoder.latencyMicros(age: 12_000, received: 1_000, done: 4_000) == 15_000)
    }

    /// The same crash end to end: a decoder whose clock went to 0 shows the
    /// frame instead of trapping.
    @Test(.timeLimit(.minutes(1))) func aFrameDecodedAfterTheClockIsGoneStillShows() async throws {
        let units = try Self.encode(frames: 1, width: 320, height: 240)
        try #require(units.count == 1)
        let decoder = BrowserVideoDecoder()
        decoder.now = { 0 }
        let collected = Collected()
        decoder.shown = { shown in collected.lock.withLock { collected.shown.append(shown) } }
        decoder.submit(frame: 0, accessUnit: units[0], keyframe: true, receivedMicros: 9_000_000, ageMicros: 40_000)
        for _ in 0..<200 where collected.lock.withLock({ collected.shown.count }) < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = collected.lock.withLock { collected.shown }
        #expect(shown.map(\.frame) == [0])
        #expect(shown.first?.latencyMicros == nil)
    }

    /// The identity of the decoder's last picture (what a grid card's snapshot copies).
    static func lastPictureID(_ decoder: BrowserVideoDecoder) async -> ObjectIdentifier? {
        await withCheckedContinuation { done in
            decoder.lastPicture { pixels in done.resume(returning: pixels.map { ObjectIdentifier($0) }) }
        }
    }

    /// Safari's still tab frame: a tab zooming to the grid, resting there and
    /// growing back holds the picture it showed (a FotMob video stopped moving
    /// inside the moving card). Before the fix the decoder had no freeze: every
    /// decoded picture was drawn and became the card's snapshot. Frozen, pictures
    /// still decode and are still reported (the stall watchdog hears them, marked
    /// held), the shown picture stays, and thawing draws the newest at once.
    @Test(.timeLimit(.minutes(1))) func aFrozenDecoderHoldsItsPictureUntilThawed() async throws {
        let units = try Self.encode(frames: 3, width: 320, height: 240)
        try #require(units.count == 3)
        let decoder = BrowserVideoDecoder()
        let collected = Collected()
        decoder.shown = { shown in collected.lock.withLock { collected.shown.append(shown) } }
        decoder.submit(frame: 0, accessUnit: units[0], keyframe: true, receivedMicros: 0, ageMicros: nil)
        for _ in 0..<200 where collected.lock.withLock({ collected.shown.count }) < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let first = try #require(await Self.lastPictureID(decoder))
        decoder.setFrozen(true)
        decoder.submit(frame: 1, accessUnit: units[1], keyframe: false, receivedMicros: 0, ageMicros: nil)
        decoder.submit(frame: 2, accessUnit: units[2], keyframe: false, receivedMicros: 0, ageMicros: nil)
        for _ in 0..<200 where collected.lock.withLock({ collected.shown.count }) < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = collected.lock.withLock { collected.shown }
        #expect(shown.map(\.frame) == [0, 1, 2], "frozen pictures still decode and are reported")
        #expect(shown.map(\.held) == [false, true, true])
        #expect(await Self.lastPictureID(decoder) == first, "the held picture is the one shown at the freeze")
        let drew = await withCheckedContinuation { done in decoder.setFrozen(false) { done.resume(returning: $0) } }
        #expect(drew, "thawing draws the picture decoded meanwhile")
        let thawed = try #require(await Self.lastPictureID(decoder))
        #expect(thawed != first)
    }

    /// I30: a picture's size becomes the layer's only as it draws, and the host gets the
    /// picture that was on the layer to hold meanwhile. The size used to change on the decode
    /// queue before the host's main-thread turn, so a layout in between (the keyboard's rise
    /// lays the page out every frame) shaped the layer for the Mac's shorter picture while the
    /// taller one was still on it, and that one, fitted in, lost width for a moment (a UI test
    /// caught 238 of 402 pt on an iPhone 17 Pro); the layer also draws a new picture a frame or
    /// more after the layout (227 of 390 pt on an iPhone 16e), which the held picture covers.
    @Test(.timeLimit(.minutes(1))) func aNewSizeIsTheLayersOnlyOnceItDraws() async throws {
        let tall = try Self.encode(frames: 1, width: 320, height: 240)
        let short = try Self.encode(frames: 1, width: 320, height: 160)
        try #require(tall.count == 1 && short.count == 1)
        let decoder = BrowserVideoDecoder()
        let pending = PendingDraws()
        decoder.setPictureResize { size, previous, draw in
            pending.lock.withLock { pending.draws.append(.init(size: size, previous: previous?.size, draw: draw)) }
        }

        decoder.submit(frame: 0, accessUnit: tall[0], keyframe: true, receivedMicros: 0, ageMicros: nil)
        let first = try await pending.next(1)
        #expect(first.size == CGSize(width: 320, height: 240))
        #expect(first.previous == nil, "no picture was on the layer before the first")
        #expect(decoder.pictureSize == nil, "nothing is on the layer before the first picture draws")
        first.draw()
        #expect(decoder.pictureSize == CGSize(width: 320, height: 240))

        decoder.submit(frame: 1, accessUnit: short[0], keyframe: true, receivedMicros: 0, ageMicros: nil)
        let second = try await pending.next(2)
        #expect(second.size == CGSize(width: 320, height: 160))
        // The host holds the taller picture over the layer until the layer shows the shorter one.
        #expect(second.previous == CGSize(width: 320, height: 240))
        // A layout now, before the host's turn, still lays the layer out for the taller picture.
        #expect(decoder.pictureSize == CGSize(width: 320, height: 240))
        second.draw()
        #expect(decoder.pictureSize == CGSize(width: 320, height: 160))
    }

    final class PendingDraws: @unchecked Sendable {
        struct Pending {
            let size: CGSize
            /// The size of the picture handed over to hold (nil: none).
            let previous: CGSize?
            let draw: BrowserVideoDecoder.Draw
        }
        let lock = NSLock()
        var draws: [Pending] = []

        /// The `count`th picture handed to the host for a layout.
        func next(_ count: Int) async throws -> Pending {
            for _ in 0..<200 where lock.withLock({ draws.count }) < count {
                try await Task.sleep(for: .milliseconds(10))
            }
            let found: Pending? = lock.withLock { draws.count >= count ? draws[count - 1] : nil }
            return try #require(found)
        }
    }

    /// Thawing with nothing held draws nothing new.
    @Test(.timeLimit(.minutes(1))) func thawingWithNothingHeldKeepsThePicture() async throws {
        let units = try Self.encode(frames: 1, width: 320, height: 240)
        try #require(units.count == 1)
        let decoder = BrowserVideoDecoder()
        let collected = Collected()
        decoder.shown = { shown in collected.lock.withLock { collected.shown.append(shown) } }
        decoder.submit(frame: 0, accessUnit: units[0], keyframe: true, receivedMicros: 0, ageMicros: nil)
        for _ in 0..<200 where collected.lock.withLock({ collected.shown.count }) < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let first = try #require(await Self.lastPictureID(decoder))
        decoder.setFrozen(true)
        let drew = await withCheckedContinuation { done in decoder.setFrozen(false) { done.resume(returning: $0) } }
        #expect(!drew)
        #expect(await Self.lastPictureID(decoder) == first)
    }
}
