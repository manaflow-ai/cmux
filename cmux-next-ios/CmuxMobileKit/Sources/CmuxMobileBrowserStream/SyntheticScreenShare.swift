// DEBUG and Demo builds only: the synthetic screen-share detector is never compiled into Production.
#if DEBUG && os(iOS)
import AVFoundation
import CmuxMobileTransport
import CoreMedia
import CoreVideo
import Foundation
import UIKit
import VideoToolbox

/// Synthetic host pictures through the real screen-share sink, VideoToolbox decoder and display
/// renderer (cmux-next-ios/FlowSuite/SYNTHETIC-SCREEN-SHARING.md). A decode callback alone is not
/// presentation: with a host view the renderer's displayed pixels are read back.
///
/// The pixel half needs a composited layer, which needs a window in a window scene. The kit's
/// SwiftPM test host has none (`connectedScenes` is empty there, and `displayedPixelBuffer()`
/// stays nil: cmux#63092 at cebabaaa0936), so the kit test runs the decode half and the app runs
/// both (`SyntheticScreenShareProbe`, read by `SyntheticScreenSharingUITests`).
@MainActor
public enum SyntheticScreenShare {
    public static let frameCount = 20
    /// Delivery to displayed pixels, p95.
    public static let budgetMilliseconds = 250.0

    public struct Result: Sendable {
        public var width: Int32
        public var height: Int32
        public var received = 0
        public var decoded = 0
        public var presented = 0
        public var p95Milliseconds: Double?
        public var wallSeconds = 0.0
        public var failure: String?
        public var passed: Bool { failure == nil }

        public var line: String {
            "SCREEN_SHARE_SYNTHETIC width=\(width) height=\(height) received=\(received) decoded=\(decoded) "
                + "presented=\(presented) p95_ms=\(p95Milliseconds.map { String(format: "%.1f", $0) } ?? "-") "
                + "wall_s=\(String(format: "%.2f", wallSeconds))" + (failure.map { " failure=\($0)" } ?? "")
        }
    }

    /// Feeds `frameCount` encoded pictures through the production sink. With `host`, the decoder's
    /// layer is put in it and every frame must reach the renderer's displayed pixels within 2 s,
    /// p95 under the budget; without, every frame must decode in order at its size.
    public static func run(width: Int32, height: Int32, presentingIn host: UIView?) async -> Result {
        let wallStart = ProcessInfo.processInfo.systemUptime
        var result = await measure(width: width, height: height, presentingIn: host)
        result.wallSeconds = ProcessInfo.processInfo.systemUptime - wallStart
        return result
    }

    private static func measure(width: Int32, height: Int32, presentingIn host: UIView?) async -> Result {
        var result = Result(width: width, height: height)
        guard let units = encode(frames: frameCount, width: width, height: height) else {
            result.failure = "the encoder could not start"
            return result
        }
        result.received = units.count
        guard units.count == frameCount else {
            result.failure = "the synthetic host encoded \(units.count) of \(frameCount) frames"
            return result
        }

        let model = StreamedBrowserModel(tab: "synthetic-screen", url: nil) { _ in NoConnection() }
        let sink = Sink(model: model)
        let decoded = Decoded()
        let originalShown = model.decoder.shown
        model.decoder.shown = { frame in
            decoded.lock.withLock { decoded.shown.append(frame) }
            originalShown(frame)
        }
        model.decoder.now = { DispatchTime.now().uptimeNanoseconds / 1_000 }
        let layer = model.decoder.layer
        if let host {
            layer.frame = host.bounds
            host.layer.addSublayer(layer)
        }
        defer {
            layer.removeFromSuperlayer()
            model.close()
        }

        var latencies: [Double] = []
        for (index, unit) in units.enumerated() {
            let received = DispatchTime.now().uptimeNanoseconds / 1_000
            sink.browserFrame(BrowserStreamFrame(stream: 0, frame: UInt32(index), keyframe: index == 0,
                                                 accessUnit: unit, captureMicros: received,
                                                 receivedMicros: received, ageMicros: 0))
            // Each frame is a different grey: a frozen or stale display fails even while decoding
            // and its callbacks keep working.
            let grey = 40 + index * 20
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            var wasDecoded = false
            var lastPixels: CVPixelBuffer?
            var done = false
            repeat {
                // enqueue can present before the decoder queue calls shown: require both.
                wasDecoded = wasDecoded || decoded.lock.withLock { decoded.shown.last?.frame == UInt32(index) }
                if host != nil {
                    lastPixels = layer.sampleBufferRenderer.displayedPixelBuffer() ?? lastPixels
                    done = wasDecoded && lastPixels.map { matches($0, grey: grey, width: width, height: height) } == true
                } else {
                    done = wasDecoded
                }
                if done { break }
                try? await Task.sleep(for: .milliseconds(5))
            } while ProcessInfo.processInfo.systemUptime < deadline
            guard wasDecoded else {
                result.failure = "frame \(index) was never decoded"
                break
            }
            result.decoded += 1
            guard done else {
                result.failure = "frame \(index) was decoded but not presented; renderer \(layer.sampleBufferRenderer.status.rawValue), "
                    + "displayed \(lastPixels.map(describe) ?? "none")"
                break
            }
            if host != nil {
                result.presented += 1
                latencies.append(Double(DispatchTime.now().uptimeNanoseconds / 1_000 - received) / 1_000)
            }
        }
        guard result.passed else { return result }

        let shown = decoded.lock.withLock { decoded.shown }
        if shown.map(\.frame) != (0..<frameCount).map(UInt32.init) {
            result.failure = "frames decoded out of order: \(shown.map(\.frame))"
        } else if !shown.allSatisfy({ !$0.held && $0.width == width && $0.height == height }) {
            result.failure = "a decoded frame was held or the wrong size"
        } else if layer.sampleBufferRenderer.status == .failed {
            result.failure = "the renderer failed"
        } else if host != nil {
            let p95 = latencies.sorted()[Int(ceil(Double(latencies.count) * 0.95)) - 1]
            result.p95Milliseconds = p95
            if p95 >= budgetMilliseconds {
                result.failure = "delivery-to-displayed-pixels p95 \(p95) ms is over \(budgetMilliseconds) ms"
            }
        }
        return result
    }

    private final class Decoded: @unchecked Sendable {
        let lock = NSLock()
        var shown: [BrowserVideoDecoder.Shown] = []
    }

    /// The host side is synthetic: nothing is sent and the clock is the decoder's.
    private final class NoConnection: BrowserStreamConnection, @unchecked Sendable {
        func send(message: Data) throws {}
        func send(input: Data, mustDeliver: Bool) throws {}
        func requestKeyframe() {}
        func noteDecode(micros: UInt32) {}
        func stats() -> BrowserStreamStats { BrowserStreamStats() }
        func nowMicros() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000 }
        func setVisible(_ visible: Bool) {}
        func close() {}
    }

    private final class Units: @unchecked Sendable {
        let lock = NSLock()
        var units: [Data] = []
    }

    /// Real H.264 from VideoToolbox, framed as the Mac sends it (Annex-B, SPS and PPS before each
    /// IDR); frame n is filled with grey 40 + 20n.
    static func encode(frames: Int, width: Int32, height: Int32) -> [Data]? {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let session = created else { return nil }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let collected = Units()
        for n in 0..<frames {
            var pixels: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &pixels)
            guard let buffer = pixels else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(40 + n * 20), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let properties: CFDictionary? = n == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: Int64(n), timescale: 30),
                                            duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { _, _, sample in
                guard let sample else { return }
                let unit = annexB(sample)
                collected.lock.withLock { collected.units.append(unit) }
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        return collected.lock.withLock { collected.units }
    }

    /// AVCC sample to Annex-B, with the parameter sets in front of a keyframe.
    nonisolated static func annexB(_ sample: CMSampleBuffer) -> Data {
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

    private static func describe(_ pixels: CVPixelBuffer) -> String {
        "\(CVPixelBufferGetWidth(pixels))x\(CVPixelBufferGetHeight(pixels)) format \(CVPixelBufferGetPixelFormatType(pixels))"
    }

    private static func matches(_ pixels: CVPixelBuffer, grey: Int, width: Int32, height: Int32) -> Bool {
        guard CVPixelBufferGetWidth(pixels) == Int(width), CVPixelBufferGetHeight(pixels) == Int(height),
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let grey = Int(UInt8(truncatingIfNeeded: grey))
        let format = CVPixelBufferGetPixelFormatType(pixels)
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return false }
            let value = Int(base.assumingMemoryBound(to: UInt8.self).pointee)
            let expected = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ? 16 + Int((Double(grey) * 219 / 255).rounded()) : grey
            return abs(value - expected) <= 6
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(pixels) else { return false }
            let values = base.assumingMemoryBound(to: UInt8.self)
            return (0..<3).allSatisfy { abs(Int(values[$0]) - grey) <= 6 }
        default:
            return false
        }
    }
}
#endif
