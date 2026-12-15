import CoreMedia
@testable import CmuxNextRemoteView
import Foundation
import Testing

/// Differential verification of #83923's memchr Annex-B scan and single-copy sample build (fastpath-verify, Leo
/// 2026-12-15: "there's more wrt optimizing and good code and verification"): ``RemoteAnnexB/nalRanges(_:)``,
/// ``RemoteAnnexB/parse(_:codec:)`` (both overloads), ``RemoteAnnexB/scan(_:codec:)`` and
/// ``RemoteVideoFormat/sampleBuffer(annexB:scanned:format:)`` against the byte-wise scan they replaced, kept below as
/// the oracle, on seeded (SplitMix64) random streams: 3- and 4-byte start codes, long zero runs before a start code,
/// emulation-prevention bytes, empty NAL units, start codes at the buffer's ends and across word boundaries, truncated
/// tails, all-zero buffers and sliced `Data` (a nonzero `startIndex`). `CMUX_FASTPATH_ITERATIONS` sets the stream
/// count (PR CI default small; the scheduled fleet job raises it), `CMUX_FASTPATH_SEED` replays one stream.
struct RemoteAnnexBDifferentialTests {
    static let iterations = ProcessInfo.processInfo.environment["CMUX_FASTPATH_ITERATIONS"].flatMap(Int.init).map { $0 * 20 } ?? 3_000
    static let fixedSeed = ProcessInfo.processInfo.environment["CMUX_FASTPATH_SEED"].flatMap(UInt64.init)

    @Test func scanParseAndSampleMatchByteWiseScan() throws {
        let format = try #require(
            RemoteVideoFormat.formatDescription(codec: .h264, parameterSets: RemoteDecoderPrewarm.parameterSets)
        )
        let annexB = RemoteAnnexB()
        for seed in Self.seeds() {
            var rng = AnnexBSplitMix64(seed: seed)
            let bytes = AnnexBGen.stream(&rng)
            let codec: RemoteVideoCodec = rng.chance() ? .h264 : .hevc
            let tag = Comment(rawValue: "seed \(seed) codec \(codec) bytes \(bytes.count)")
            #expect(annexB.nalRanges(bytes) == LegacyAnnexB.nalRanges(bytes), tag)
            let expected = LegacyAnnexB.parse(bytes, codec: codec)
            #expect(annexB.parse(bytes, codec: codec) == expected, tag)
            // A slice of a larger buffer: the fast paths read through `withUnsafeBytes`, whose ranges start at the slice.
            let pad = rng.below(9)
            let backing = Data((0..<pad).map { _ in UInt8(truncatingIfNeeded: rng.next()) } + bytes + [0xAB])
            let data = backing[backing.startIndex + pad..<backing.endIndex - 1]
            #expect(annexB.parse(data, codec: codec) == expected, tag)
            let scanned = annexB.scan(data, codec: codec)
            #expect(scanned.parameterSets == expected.parameterSets, tag)
            #expect(scanned.sliceCount == expected.sliceCount, tag)
            #expect(scanned.isRandomAccess == expected.isRandomAccess, tag)
            #expect(scanned.sampleByteCount == expected.lengthPrefixed.count, tag)
            #expect(scanned.hasSampleData == !expected.lengthPrefixed.isEmpty, tag)
            let sample = RemoteVideoFormat.sampleBuffer(annexB: data, scanned: scanned, format: format)
            if expected.lengthPrefixed.isEmpty {
                #expect(sample == nil, tag)
            } else {
                let built = try #require(sample, tag)
                #expect(try Self.blockBytes(built) == expected.lengthPrefixed, tag)
            }
        }
    }

    /// Fixed edge cases the generator reaches only by chance, each its own named row.
    @Test(arguments: [
        ("empty", [UInt8]()),
        ("one zero", [0]),
        ("two zeros", [0, 0]),
        ("three-byte code only", [0, 0, 1]),
        ("four-byte code only", [0, 0, 0, 1]),
        ("code then one byte", [0, 0, 1, 0x65]),
        ("code at the very end", [0x09, 0x10, 0, 0, 1]),
        ("truncated code at end", [0, 0, 1, 0x41, 0x9A, 0, 0]),
        ("trailing zero tail", [0, 0, 1, 0x41, 0x9A, 0, 0, 0]),
        ("all zeros", [UInt8](repeating: 0, count: 67)),
        ("zeros then code", [UInt8](repeating: 0, count: 33) + [1, 0x65, 0x88]),
        ("back-to-back codes (empty NALs)", [0, 0, 1, 0, 0, 1, 0, 0, 0, 1, 0x41, 0x01]),
        ("emulation prevention", [0, 0, 1, 0x41, 0, 0, 3, 1, 0, 0, 3, 0, 0, 0, 1, 0x41]),
        ("code straddles word", [UInt8](repeating: 0x7F, count: 6) + [0, 0, 1, 0x65] + [UInt8](repeating: 0x7F, count: 5) + [0, 0, 0, 1, 0x41]),
        ("leading garbage", [0x41, 0x42, 0, 0x43, 0, 0, 2, 0, 0, 1, 0x65, 0x11]),
        ("00 00 00 00 01", [0, 0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 0, 1, 0x68, 0xCE]),
    ] as [(String, [UInt8])])
    func edgeCasesMatchByteWiseScan(_ name: String, _ bytes: [UInt8]) {
        let annexB = RemoteAnnexB()
        let tag = Comment(rawValue: name)
        #expect(annexB.nalRanges(bytes) == LegacyAnnexB.nalRanges(bytes), tag)
        for codec in [RemoteVideoCodec.h264, .hevc] {
            let expected = LegacyAnnexB.parse(bytes, codec: codec)
            #expect(annexB.parse(bytes, codec: codec) == expected, tag)
            #expect(annexB.parse(Data(bytes), codec: codec) == expected, tag)
            let scanned = annexB.scan(Data(bytes), codec: codec)
            #expect(scanned.sampleByteCount == expected.lengthPrefixed.count, tag)
            #expect(scanned.parameterSets == expected.parameterSets, tag)
            #expect(scanned.sliceCount == expected.sliceCount, tag)
        }
    }

    /// Worst-case inputs (scripts/measure/worst-case-inputs.md): 1 MiB with a start code every 4 bytes (one-byte NAL
    /// units, the most ranges per byte) and 1 MiB of zeros (memchr stops on every byte). Equal output, and the
    /// memchr scan must not lose to the byte-wise one by more than 2x where it cannot skip anything.
    @Test(arguments: ["dense-start-codes", "all-zeros", "dense-4-byte-codes"])
    func worstCaseOneMiBStaysLinearAndEqual(_ shape: String) throws {
        let size = 1 << 20
        let bytes: [UInt8] = switch shape {
        case "all-zeros": [UInt8](repeating: 0, count: size)
        case "dense-4-byte-codes": (0..<size).map { [0, 0, 0, 1, 0x41][$0 % 5] }
        default: (0..<size).map { [0, 0, 1, 0x41][$0 % 4] }
        }
        let data = Data(bytes)
        let annexB = RemoteAnnexB()
        let expected = LegacyAnnexB.parse(bytes, codec: .h264)
        #expect(annexB.parse(data, codec: .h264) == expected)
        #expect(annexB.scan(data, codec: .h264).sampleByteCount == expected.lengthPrefixed.count)
        let clock = ContinuousClock()
        var fast: [Duration] = []
        var legacy: [Duration] = []
        for _ in 0..<5 {
            legacy.append(clock.measure { _ = LegacyAnnexB.parse([UInt8](data), codec: .h264) })
            fast.append(clock.measure { _ = annexB.scan(data, codec: .h264) })
        }
        let fastMs = Self.median(fast)
        let legacyMs = Self.median(legacy)
        print("BENCH-WORST remote_annexb_\(shape) bytes=\(size) legacy_p50_ms=\(String(format: "%.2f", legacyMs)) "
            + "scan_p50_ms=\(String(format: "%.2f", fastMs))")
        #expect(fastMs < max(legacyMs * 2, 5), "memchr scan on \(shape) must stay linear")
    }

    static func seeds() -> [UInt64] {
        if let fixedSeed { return [fixedSeed] }
        var rng = AnnexBSplitMix64(seed: 0xA22E_B000)
        return (0..<iterations).map { _ in rng.next() }
    }

    private static func median(_ values: [Duration]) -> Double {
        let ms = values.map { Double($0.components.seconds) * 1000 + Double($0.components.attoseconds) / 1e15 }.sorted()
        return ms[ms.count / 2]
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
}

nonisolated struct AnnexBSplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    mutating func chance() -> Bool { next() & 1 == 0 }
}

/// Random Annex-B streams built from pieces the scan branches on.
nonisolated enum AnnexBGen {
    static let h264Headers: [UInt8] = [0x67, 0x68, 0x09, 0x65, 0x41, 0x01, 0x06, 0x0C]
    static let hevcHeaders: [UInt8] = [0x40, 0x42, 0x44, 0x46, 0x26, 0x02, 0x2A, 0x4E]

    static func stream(_ rng: inout AnnexBSplitMix64) -> [UInt8] {
        var out: [UInt8] = []
        if rng.below(4) == 0 { out += noise(&rng, count: rng.below(12)) } // bytes before the first start code
        let pieces = rng.below(10)
        for _ in 0..<pieces {
            switch rng.below(10) {
            case 0: out += [UInt8](repeating: 0, count: 1 + rng.below(40)) // a zero run
            case 1: out += [0, 0, 1] // an empty NAL (code right after code)
            case 2: out += [0, 0, 3] // emulation prevention outside a NAL
            default:
                out += rng.chance() ? [0, 0, 1] : [0, 0, 0, 1]
                let header = rng.chance() ? h264Headers[rng.below(h264Headers.count)] : hevcHeaders[rng.below(hevcHeaders.count)]
                out.append(header)
                if rng.chance() { out.append(0x01) } // HEVC's second header byte
                out += noise(&rng, count: rng.below(rng.below(8) == 0 ? 300 : 24))
            }
        }
        switch rng.below(6) { // the tail
        case 0: out += [0]
        case 1: out += [0, 0]
        case 2: out += [0, 0, 0]
        case 3: out += [0, 0, 1]
        default: break
        }
        if rng.below(40) == 0 { out = [UInt8](repeating: 0, count: rng.below(70)) }
        return out
    }

    /// Payload bytes biased toward 0x00, 0x01 and 0x03 so start codes and near-misses land everywhere.
    static func noise(_ rng: inout AnnexBSplitMix64, count: Int) -> [UInt8] {
        (0..<count).map { _ in
            switch rng.below(8) {
            case 0, 1: 0
            case 2: 1
            case 3: 3
            default: UInt8(truncatingIfNeeded: rng.next())
            }
        }
    }
}

/// `RemoteAnnexB.nalRanges` and `parse` as they were before #83923: the byte-wise start-code scan.
nonisolated enum LegacyAnnexB {
    static func nalRanges(_ bytes: [UInt8]) -> [Range<Int>] {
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
        return ranges
    }

    static func parse(_ bytes: [UInt8], codec: RemoteVideoCodec) -> RemoteAnnexB.Parsed {
        var parsed = RemoteAnnexB.Parsed()
        var vps: [UInt8]?
        var sps: [UInt8]?
        var pps: [UInt8]?
        for range in nalRanges(bytes) {
            switch RemoteAnnexB.NALType(header: bytes[range.lowerBound], codec: codec) {
            case .vps: vps = Array(bytes[range])
            case .sps: sps = Array(bytes[range])
            case .pps: pps = Array(bytes[range])
            case .delimiter: continue
            case let .other(isSlice, isRandomAccess):
                if isSlice { parsed.sliceCount += 1 }
                if isRandomAccess { parsed.isRandomAccess = true }
                let length = UInt32(range.count)
                parsed.lengthPrefixed += [UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
                parsed.lengthPrefixed += bytes[range]
            }
        }
        switch codec {
        case .h264:
            if let sps, let pps { parsed.parameterSets = [sps, pps] }
        case .hevc:
            if let vps, let sps, let pps { parsed.parameterSets = [vps, sps, pps] }
        }
        return parsed
    }
}
