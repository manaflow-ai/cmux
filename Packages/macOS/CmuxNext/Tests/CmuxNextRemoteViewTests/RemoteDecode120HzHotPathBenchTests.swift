@testable import CmuxNextRemoteView
import CoreMedia
import Foundation
import Testing

/// Correctness and 120 Hz Apple Silicon benchmark for the direct Annex-B → `CMBlockBuffer`
/// decode preparation path (`RemoteAnnexB.scan` + `RemoteVideoFormat.sampleBuffer(annexB:scanned:format:)`).
@Suite("RemoteDecode120HzHotPathBenchTests")
struct RemoteDecode120HzHotPathBenchTests {
    /// 120 Hz frame budget in milliseconds (`1000 / 120`).
    private static let frameBudgetMs = 8.33

    @Test func scannedDirectSampleBufferMatchesLegacyParseAcrossEdgeCases() throws {
        let format = try #require(
            RemoteVideoFormat.formatDescription(codec: .h264, parameterSets: RemoteDecoderPrewarm.parameterSets)
        )
        let annexB = RemoteAnnexB()
        let cases: [(name: String, codec: RemoteVideoCodec, bytes: [UInt8])] = [
            (
                "single-nal-p-frame-4byte-start-code",
                .h264,
                [0, 0, 0, 1, 0x41, 0x9A, 0x00, 0x00, 0x03, 0x01, 0xFF, 0x00, 0x00]
            ),
            (
                "multi-nal-3byte-and-5byte-zero-padded-with-aud",
                .h264,
                [0, 0, 1, 0x09, 0x10]
                    + [0, 0, 0, 1] + RemoteDecoderPrewarm.parameterSets[0]
                    + [0, 0, 1] + RemoteDecoderPrewarm.parameterSets[1]
                    + [0, 0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00, 0x00]
                    + [0, 0, 0, 1, 0x65, 0x11, 0x22, 0x33, 0x00]
            ),
            (
                "hevc-vps-sps-pps-and-irap",
                .hevc,
                [0, 0, 0, 1, 0x40, 0x01, 0xAA]
                    + [0, 0, 0, 1, 0x42, 0x01, 0xBB]
                    + [0, 0, 0, 1, 0x44, 0x01, 0xCC]
                    + [0, 0, 1, 0x46, 0x01, 0xDD]
                    + [0, 0, 0, 1, 0x26, 0x01, 0xDE, 0xAD, 0xBE, 0xEF]
            ),
        ]

        for entry in cases {
            let data = Data(entry.bytes)
            let parsed = annexB.parse(data, codec: entry.codec)
            let scanned = annexB.scan(data, codec: entry.codec)

            #expect(scanned.parameterSets == parsed.parameterSets, Comment(rawValue: entry.name))
            #expect(scanned.sliceCount == parsed.sliceCount, Comment(rawValue: entry.name))
            #expect(scanned.isRandomAccess == parsed.isRandomAccess, Comment(rawValue: entry.name))
            #expect(scanned.sampleByteCount == parsed.lengthPrefixed.count, Comment(rawValue: entry.name))

            if entry.codec == .h264 {
                let directSample = try #require(
                    RemoteVideoFormat.sampleBuffer(annexB: data, scanned: scanned, format: format)
                )
                let legacySample = try #require(
                    RemoteVideoFormat.sampleBuffer(lengthPrefixed: parsed.lengthPrefixed, format: format)
                )
                #expect(try Self.blockBytes(directSample) == Self.blockBytes(legacySample), Comment(rawValue: entry.name))
                #expect(try Self.blockBytes(directSample) == parsed.lengthPrefixed, Comment(rawValue: entry.name))
            }
        }
    }

    @Test func directAnnexBPrep120HzThroughputBenchmark() throws {
        let format = try #require(
            RemoteVideoFormat.formatDescription(codec: .h264, parameterSets: RemoteDecoderPrewarm.parameterSets)
        )
        let frameCount = 240
        let payloadBytes = 128 * 1024
        let frames: [Data] = (0..<frameCount).map { index in
            Self.syntheticPFrame(payloadBytes: payloadBytes, seed: UInt8(truncatingIfNeeded: index &+ 1))
        }

        // Verify byte-exact output on first frame before timing.
        let annexB = RemoteAnnexB()
        let firstLegacy = try #require(
            RemoteVideoFormat.sampleBuffer(
                lengthPrefixed: Self.legacyParseByteWise(frames[0], codec: .h264),
                format: format
            )
        )
        let firstScanned = annexB.scan(frames[0], codec: .h264)
        let firstDirect = try #require(
            RemoteVideoFormat.sampleBuffer(annexB: frames[0], scanned: firstScanned, format: format)
        )
        #expect(try Self.blockBytes(firstDirect) == Self.blockBytes(firstLegacy))

        let clock = ContinuousClock()
        var beforeUs: [Double] = []
        var afterUs: [Double] = []
        beforeUs.reserveCapacity(frameCount)
        afterUs.reserveCapacity(frameCount)

        // Warmup
        for index in 0..<8 {
            _ = Self.legacyParseByteWise(frames[index], codec: .h264)
            let scan = annexB.scan(frames[index], codec: .h264)
            _ = RemoteVideoFormat.sampleBuffer(annexB: frames[index], scanned: scan, format: format)
        }

        // Before: Data -> [UInt8] copy -> byte-by-byte start-code scan -> lengthPrefixed [UInt8] copy -> CMBlockBuffer copy.
        for frame in frames {
            let elapsed = clock.measure {
                let lengthPrefixed = Self.legacyParseByteWise(frame, codec: .h264)
                let sample = RemoteVideoFormat.sampleBuffer(lengthPrefixed: lengthPrefixed, format: format)
                #expect(sample != nil)
            }
            beforeUs.append(Self.micros(elapsed))
        }

        // After: in-place memchr scan on Data -> single direct copy into CMBlockBuffer.
        for frame in frames {
            let elapsed = clock.measure {
                let scanned = annexB.scan(frame, codec: .h264)
                let sample = RemoteVideoFormat.sampleBuffer(annexB: frame, scanned: scanned, format: format)
                #expect(sample != nil)
            }
            afterUs.append(Self.micros(elapsed))
        }

        let beforeStats = Self.percentiles(beforeUs)
        let afterStats = Self.percentiles(afterUs)
        let speedup = beforeStats.p50 / max(afterStats.p50, 0.001)
        print(
            "BENCH-120HZ remote_annexb_prep frames=\(frameCount) bytes=\(payloadBytes) "
                + "before_p50_us=\(String(format: "%.1f", beforeStats.p50)) "
                + "before_p95_us=\(String(format: "%.1f", beforeStats.p95)) "
                + "after_p50_us=\(String(format: "%.1f", afterStats.p50)) "
                + "after_p95_us=\(String(format: "%.1f", afterStats.p95)) "
                + "speedup=\(String(format: "%.2f", speedup))x"
        )
        #expect(afterStats.p50 < beforeStats.p50, "direct scan + single-copy CMBlockBuffer must beat triple-copy byte scan")
        #expect(afterStats.p95 / 1000.0 < Self.frameBudgetMs, "direct Annex-B prep p95 must stay well under 8.33 ms 120 Hz budget")
    }

    @Test func hardwareDecode120FramesStaysInside120HzBudget() throws {
        let encoder = try #require(SyntheticFrameEncoder(codec: .h264, width: 1280, height: 720))
        let collected = EncodedUnitCollector()
        for index in 0..<120 {
            let buffer = try #require(encoder.makeBuffer())
            SyntheticFramePainter.paint(.init(counter: UInt16(index), pointer: CGPoint(x: Double((index * 11) % 1280), y: Double((index * 7) % 720))), into: buffer)
            encoder.encode(buffer, index: index, forceKeyframe: index == 0) { encoded in
                guard let encoded else { return }
                let unit = RemoteAccessUnit(
                    frame: UInt32(index),
                    flags: encoded.keyframe ? [.keyframe] : [],
                    tCaptureMicros: UInt64(index) * 8_333,
                    data: encoded.data,
                    codec: .h264
                )
                collected.append(unit)
            }
        }
        encoder.flush()
        let units = collected.sortedUnits()
        #expect(units.count == 120)

        let decoder = RemoteVideoDecoder()
        let clock = ContinuousClock()
        var decodeMs: [Double] = []
        decodeMs.reserveCapacity(units.count)
        for unit in units {
            let elapsed = try clock.measure {
                _ = try decoder.decode(unit)
            }
            decodeMs.append(Self.micros(elapsed) / 1000.0)
        }
        // Drop cold frame 0 (VTDecompressionSessionCreate) for steady-state 120 Hz frame pacing stats.
        let steady = Self.percentiles(Array(decodeMs.dropFirst()))
        print(
            "BENCH-120HZ remote_video_decode_720p frames=\(units.count - 1) hardware=\(decoder.isHardware) "
                + "p50_ms=\(String(format: "%.3f", steady.p50)) "
                + "p95_ms=\(String(format: "%.3f", steady.p95)) "
                + "max_ms=\(String(format: "%.3f", steady.max))"
        )
        if decoder.isHardware {
            #expect(steady.p95 < Self.frameBudgetMs, "steady-state 720p hardware decode p95 (\(steady.p95) ms) must stay under 8.33 ms 120 Hz budget")
        }
    }

    /// Faithful reproduction of the pre-change `RemoteAnnexB.parse(Data)` path for same-binary before/after comparison.
    private static func legacyParseByteWise(_ data: Data, codec: RemoteVideoCodec) -> [UInt8] {
        let bytes = [UInt8](data)
        var starts: [(code: Int, nal: Int)] = []
        var i = 0
        let n = bytes.count
        while i + 3 <= n {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, i + 3))
                    i += 3
                    continue
                }
                if i + 4 <= n, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                    starts.append((i, i + 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        var ranges: [Range<Int>] = []
        for (index, start) in starts.enumerated() {
            let isLast = index + 1 == starts.count
            var end = isLast ? n : starts[index + 1].code
            while !isLast, end > start.nal, bytes[end - 1] == 0 { end -= 1 }
            if end > start.nal { ranges.append(start.nal..<end) }
        }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 16)
        for range in ranges {
            let header = bytes[range.lowerBound]
            let isParamOrAud: Bool = switch codec {
            case .h264: [7, 8, 9].contains(header & 0x1F)
            case .hevc: [32, 33, 34, 35].contains((header >> 1) & 0x3F)
            }
            if isParamOrAud { continue }
            let length = UInt32(range.count)
            out.append(UInt8(length >> 24))
            out.append(UInt8((length >> 16) & 0xFF))
            out.append(UInt8((length >> 8) & 0xFF))
            out.append(UInt8(length & 0xFF))
            out.append(contentsOf: bytes[range])
        }
        return out
    }

    /// Realistic compressed P-frame payload (mostly non-zero CABAC entropy bytes with occasional
    /// emulation-prevented `00 00 03` sequences, never containing spurious start codes).
    private static func syntheticPFrame(payloadBytes: Int, seed: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0, count: 4 + payloadBytes)
        bytes[3] = 1
        bytes[4] = 0x41 // H.264 non-IDR coded slice
        var state: UInt32 = 0x9E37_79B9 ^ UInt32(seed)
        for index in 5..<bytes.count {
            state = state &* 1_664_525 &+ 1_013_904_223
            let value = UInt8((state >> 24) & 0xFF)
            // Keep realistic ~1% zero density without accidental 00 00 01 start codes.
            bytes[index] = value == 0 ? 0x03 : value
        }
        // Inject periodic emulation-prevention sequences (`00 00 03`) every 4 KB.
        var offset = 4096
        while offset + 3 < bytes.count {
            bytes[offset] = 0x00
            bytes[offset + 1] = 0x00
            bytes[offset + 2] = 0x03
            offset += 4096
        }
        return Data(bytes)
    }

    private static func blockBytes(_ sample: CMSampleBuffer) throws -> [UInt8] {
        let block = try #require(CMSampleBufferGetDataBuffer(sample))
        let count = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: raw.baseAddress!)
        }
        #expect(status == noErr)
        return bytes
    }

    private static func micros(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000_000.0 + Double(c.attoseconds) / 1_000_000_000_000.0
    }

    private static func percentiles(_ values: [Double]) -> (p50: Double, p95: Double, max: Double) {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0) }
        func pick(_ p: Double) -> Double {
            sorted[min(sorted.count - 1, Int((p * Double(sorted.count - 1)).rounded()))]
        }
        return (pick(0.50), pick(0.95), sorted.last ?? 0)
    }
}

private nonisolated final class EncodedUnitCollector: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var units: [RemoteAccessUnit] = []

    func append(_ unit: RemoteAccessUnit) {
        lock.withLock { units.append(unit) }
    }

    func sortedUnits() -> [RemoteAccessUnit] {
        lock.withLock { units.sorted { $0.frame < $1.frame } }
    }
}
