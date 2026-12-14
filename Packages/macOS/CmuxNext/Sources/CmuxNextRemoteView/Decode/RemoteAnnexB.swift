public import Foundation

/// Annex-B parsing for H.264 and HEVC access units: splits on start codes,
/// pulls out the parameter sets (VPS/SPS/PPS) for the format description,
/// and rewrites the remaining NAL units with 4-byte big-endian lengths
/// (the form VideoToolbox decodes).
public struct RemoteAnnexB {
    public nonisolated init() {}
    public struct Parsed: Sendable, Equatable {
        /// H.264: [SPS, PPS]. HEVC: [VPS, SPS, PPS]. Empty when the access
        /// unit carries none (every non-key frame).
        public var parameterSets: [[UInt8]] = []
        /// Every other NAL unit (access unit delimiters dropped), each
        /// prefixed with its 4-byte big-endian length.
        public var lengthPrefixed: [UInt8] = []
        /// An IDR (H.264) or IRAP picture (HEVC: BLA, IDR, CRA).
        public var isRandomAccess = false
        /// Coded slice NAL units.
        public var sliceCount = 0
    }

    /// Zero-copy scan of one Annex-B access unit: extracts parameter sets (only on keyframes)
    /// and records byte ranges of payload NAL units so the decoder can write length-prefixed
    /// bytes straight into a single `CMBlockBuffer` without intermediate `[UInt8]` copies.
    nonisolated struct Scanned: Sendable, Equatable {
        var parameterSets: [[UInt8]] = []
        /// Inline first payload NAL range so single-NAL P-frames allocate zero arrays.
        var firstSampleRange: Range<Int>?
        var extraSampleRanges: [Range<Int>] = []
        var sampleByteCount = 0
        var isRandomAccess = false
        var sliceCount = 0

        var hasSampleData: Bool { sampleByteCount > 0 }

        mutating func appendSampleRange(_ range: Range<Int>) {
            if firstSampleRange == nil {
                firstSampleRange = range
            } else {
                extraSampleRanges.append(range)
            }
            sampleByteCount += 4 + range.count
        }
    }

    /// Ranges of the NAL units in `bytes`, start codes removed. Accepts 3- and
    /// 4-byte start codes; trailing zero bytes before a start code belong to
    /// the start code.
    public nonisolated func nalRanges(_ bytes: [UInt8]) -> [Range<Int>] {
        bytes.withUnsafeBufferPointer { buffer in
            var ranges: [Range<Int>] = []
            forEachNALRange(in: buffer) { range in
                ranges.append(range)
            }
            return ranges
        }
    }

    /// Scans `bytes` in a single pass using `memchr` to jump straight to `0x00`
    /// start-code prefixes instead of inspecting every entropy-coded byte.
    private nonisolated func forEachNALRange(
        in bytes: UnsafeBufferPointer<UInt8>,
        _ body: (Range<Int>) -> Void
    ) {
        let count = bytes.count
        guard count >= 3, let base = bytes.baseAddress else { return }
        let limit = count - 2
        var index = 0
        var nalStart = -1

        while index < limit {
            guard let found = memchr(base + index, 0, limit - index) else { break }
            let zero = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
            if base[zero + 1] == 0 {
                let nextStart: Int
                if base[zero + 2] == 1 {
                    nextStart = zero + 3
                } else if zero + 3 < count, base[zero + 2] == 0, base[zero + 3] == 1 {
                    nextStart = zero + 4
                } else {
                    index = zero + 1
                    continue
                }
                if nalStart >= 0 {
                    var end = zero
                    while end > nalStart, base[end - 1] == 0 { end -= 1 }
                    if end > nalStart { body(nalStart..<end) }
                }
                nalStart = nextStart
                index = nextStart
                continue
            }
            index = zero + 1
        }

        if nalStart >= 0, count > nalStart {
            body(nalStart..<count)
        }
    }

    /// Scans `data` in-place with zero payload copies, returning parameter sets (when present)
    /// and the byte ranges of every NAL unit to emit into a length-prefixed `CMBlockBuffer`.
    nonisolated func scan(_ data: Data, codec: RemoteVideoCodec) -> Scanned {
        data.withUnsafeBytes { raw in
            scan(raw.bindMemory(to: UInt8.self), codec: codec)
        }
    }

    private nonisolated func scan(_ bytes: UnsafeBufferPointer<UInt8>, codec: RemoteVideoCodec) -> Scanned {
        var scanned = Scanned()
        var vps: [UInt8]?
        var sps: [UInt8]?
        var pps: [UInt8]?
        forEachNALRange(in: bytes) { range in
            let nal = NALType(header: bytes[range.lowerBound], codec: codec)
            switch nal {
            case .vps: vps = Array(bytes[range])
            case .sps: sps = Array(bytes[range])
            case .pps: pps = Array(bytes[range])
            case .delimiter: return
            case let .other(isSlice, isRandomAccess):
                if isSlice { scanned.sliceCount += 1 }
                if isRandomAccess { scanned.isRandomAccess = true }
                scanned.appendSampleRange(range)
            }
        }
        switch codec {
        case .h264:
            if let sps, let pps { scanned.parameterSets = [sps, pps] }
        case .hevc:
            if let vps, let sps, let pps { scanned.parameterSets = [vps, sps, pps] }
        }
        return scanned
    }

    public nonisolated func parse(_ data: Data, codec: RemoteVideoCodec) -> Parsed {
        data.withUnsafeBytes { raw in
            parse(raw.bindMemory(to: UInt8.self), codec: codec)
        }
    }

    public nonisolated func parse(_ bytes: [UInt8], codec: RemoteVideoCodec) -> Parsed {
        bytes.withUnsafeBufferPointer { buffer in
            parse(buffer, codec: codec)
        }
    }

    private nonisolated func parse(_ bytes: UnsafeBufferPointer<UInt8>, codec: RemoteVideoCodec) -> Parsed {
        var parsed = Parsed()
        parsed.lengthPrefixed.reserveCapacity(bytes.count + 16)
        var vps: [UInt8]?
        var sps: [UInt8]?
        var pps: [UInt8]?
        forEachNALRange(in: bytes) { range in
            let nal = NALType(header: bytes[range.lowerBound], codec: codec)
            switch nal {
            case .vps: vps = Array(bytes[range])
            case .sps: sps = Array(bytes[range])
            case .pps: pps = Array(bytes[range])
            case .delimiter: return
            case let .other(isSlice, isRandomAccess):
                if isSlice { parsed.sliceCount += 1 }
                if isRandomAccess { parsed.isRandomAccess = true }
                appendLengthPrefixed(bytes[range], to: &parsed.lengthPrefixed)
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

    private nonisolated func appendLengthPrefixed(_ nal: Slice<UnsafeBufferPointer<UInt8>>, to out: inout [UInt8]) {
        let length = UInt32(nal.count)
        out.append(UInt8(length >> 24))
        out.append(UInt8((length >> 16) & 0xFF))
        out.append(UInt8((length >> 8) & 0xFF))
        out.append(UInt8(length & 0xFF))
        out.append(contentsOf: nal)
    }

    nonisolated enum NALType: Equatable {
        case vps, sps, pps, delimiter
        case other(isSlice: Bool, isRandomAccess: Bool)

        nonisolated init(header: UInt8, codec: RemoteVideoCodec) {
            switch codec {
            case .h264:
                let type = header & 0x1F
                switch type {
                case 7: self = .sps
                case 8: self = .pps
                case 9: self = .delimiter
                default: self = .other(isSlice: (1...5).contains(type), isRandomAccess: type == 5)
                }
            case .hevc:
                let type = (header >> 1) & 0x3F
                switch type {
                case 32: self = .vps
                case 33: self = .sps
                case 34: self = .pps
                case 35: self = .delimiter
                default: self = .other(isSlice: type <= 31, isRandomAccess: (16...21).contains(type))
                }
            }
        }
    }
}
