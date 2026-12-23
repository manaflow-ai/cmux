import Foundation

/// The header before each frame on a wired iPhone's live frame socket (the Computer Use worker's `capture_watch`,
/// cmux-computer-use `iphone_capture`): 40 bytes, little-endian, then `payloadLength` bytes of BGRA rows.
///
/// ```text
/// 0  "CXF1"         4  width u32       8  height u32      12 pixel format u32 (CoreVideo, 'BGRA')
/// 16 bytes/row u32  20 payload u32     24 sequence u64    32 host time ns u64
/// ```
struct IPhoneLiveFrameHeader: Equatable, Sendable {
    static let size = 40
    static let magic = Data("CXF1".utf8)
    /// kCVPixelFormatType_32BGRA.
    static let bgra: UInt32 = 0x4247_5241
    /// No phone screen is larger (a 3x screen's long side is under 3000 pixels).
    static let maximumSide: UInt32 = 8192
    /// Row padding a capture buffer may carry past `width * 4`.
    static let maximumRowPadding: UInt32 = 256

    var width: Int
    var height: Int
    var bytesPerRow: Int
    var payloadLength: Int
    var sequence: UInt64
    var hostTimeNanoseconds: UInt64

    /// The header in `bytes` (exactly ``size`` of them); nil for anything this side cannot show: another magic or
    /// pixel format, no or oversized sides, rows shorter than the width or padded past ``maximumRowPadding``, or a
    /// payload that is not the rows.
    init?(_ bytes: Data) {
        guard bytes.count == Self.size, bytes.prefix(4) == Self.magic else { return nil }
        let base = bytes.startIndex
        func u32(_ at: Int) -> UInt32 {
            bytes[(base + at)..<(base + at + 4)].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        func u64(_ at: Int) -> UInt64 {
            bytes[(base + at)..<(base + at + 8)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        let width = u32(4), height = u32(8), format = u32(12), row = u32(16), payload = u32(20)
        guard format == Self.bgra, (1...Self.maximumSide).contains(width), (1...Self.maximumSide).contains(height),
              row >= width * 4, row <= width * 4 + Self.maximumRowPadding,
              UInt64(payload) == UInt64(row) * UInt64(height) else { return nil }
        self.width = Int(width)
        self.height = Int(height)
        bytesPerRow = Int(row)
        payloadLength = Int(payload)
        sequence = u64(24)
        hostTimeNanoseconds = u64(32)
    }

    /// The header's bytes (the tests' fake worker writes them).
    static func encode(width: UInt32, height: UInt32, format: UInt32 = bgra, bytesPerRow: UInt32, payloadLength: UInt32,
                       sequence: UInt64, hostTimeNanoseconds: UInt64) -> Data {
        var data = magic
        for value in [width, height, format, bytesPerRow, payloadLength] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        for value in [sequence, hostTimeNanoseconds] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }
}
