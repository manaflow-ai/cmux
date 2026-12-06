#if canImport(Compression)
import Compression
#endif
import Foundation

/// A large acpmux message, or Chief line, the Mac's mobile host sent compressed (CMUX-563): the
/// phone asks for it when it opens the `acpmux` or `chief` channel (`args.compression = "deflate"`;
/// a `chief` envelope stands in for one JSON line, read by ``DaemonClient``), and a host that
/// knows it sends each message of 16 KiB or more as one envelope, smaller ones and every
/// message of an older host as JSON text, as before (cmux-mobile-host `link_deflate.rs`):
///
/// ```text
/// 0x00 | text length (u32 BE) | deflate length (u32 BE) | raw deflate (RFC 1951) of the JSON text
/// ```
///
/// JSON never starts with 0x00, so the first byte tells the two apart. A session list is JSON
/// that deflates about 6x at the fastest level (acpmux `frame_compress.rs`: 1.2 MB to 0.2 MB).
/// The text length bounds the inflate: the phone allocates that much, at most the reader's limit
/// (`AcpmuxConnection.MessageJoiner.maxMessage` for acpmux, `DaemonClient.maxEnvelopeText` for
/// chief), and the message is refused unless the deflate stream fills it exactly.
package struct DeflatedMessage {
    package static let marker: UInt8 = 0x00
    package static let headerBytes = 9

    /// What `bytes`, an envelope's frames joined so far, hold.
    package enum State: Equatable {
        /// More frames are needed.
        case waiting
        /// The whole JSON text, and how many bytes of `bytes` the envelope took.
        case whole(Data, used: Int)
        /// Not an envelope this phone can read (too large, or the deflate stream is bad).
        case bad
    }

    package let textBytes: Int
    package let deflateBytes: Int

    /// The header of `bytes`, once its nine bytes are in.
    package init?(header bytes: Data) {
        guard bytes.count >= Self.headerBytes, bytes.first == Self.marker else { return nil }
        let start = bytes.startIndex
        func u32(_ at: Int) -> Int {
            (1...4).reduce(0) { $0 << 8 | Int(bytes[start + at + $1 - 1]) }
        }
        textBytes = u32(1)
        deflateBytes = u32(5)
    }

    package static func state(_ bytes: Data, limit: Int) -> State {
        guard let header = DeflatedMessage(header: bytes) else { return bytes.count < headerBytes ? .waiting : .bad }
        guard header.textBytes > 0, header.textBytes <= limit, header.deflateBytes > 0, header.deflateBytes <= limit else { return .bad }
        let used = headerBytes + header.deflateBytes
        guard bytes.count >= used else { return .waiting }
        let body = bytes.subdata(in: (bytes.startIndex + headerBytes)..<(bytes.startIndex + used))
        guard let text = header.inflate(body) else { return .bad }
        return .whole(text, used: used)
    }

    /// The first `count` bytes of the text of `bytes`, an envelope's frames joined so far,
    /// inflated from what is in: nil while more frames are needed for them; empty for a stream
    /// that is not deflate.
    package static func textPrefix(_ bytes: Data, count: Int) -> Data? {
        guard bytes.count > headerBytes, bytes.first == marker else { return nil }
        #if canImport(Compression)
        let body = bytes.subdata(in: (bytes.startIndex + headerBytes)..<bytes.endIndex)
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return Data() }
        defer { compression_stream_destroy(stream) }
        var text = [UInt8](repeating: 0, count: count)
        let (status, left) = text.withUnsafeMutableBufferPointer { out in
            body.withUnsafeBytes { input -> (compression_status, Int) in
                guard let dst = out.baseAddress, let src = input.bindMemory(to: UInt8.self).baseAddress else { return (COMPRESSION_STATUS_ERROR, count) }
                stream.pointee.dst_ptr = dst
                stream.pointee.dst_size = count
                stream.pointee.src_ptr = src
                stream.pointee.src_size = body.count
                return (compression_stream_process(stream, 0), stream.pointee.dst_size)
            }
        }
        if status == COMPRESSION_STATUS_ERROR { return Data() }
        // The prefix is whole once it fills `count` or the stream ended before it.
        guard left == 0 || status == COMPRESSION_STATUS_END else { return nil }
        return Data(text[0..<(count - left)])
        #else
        return Data()  // no inflater (the Linux package lane): no client there asks for envelopes
        #endif
    }

    /// The text of `body`, the envelope's deflate stream: exactly ``textBytes`` long, else nil.
    package func inflate(_ body: Data) -> Data? {
        #if canImport(Compression)
        var text = Data(count: textBytes + 1)
        let written = text.withUnsafeMutableBytes { out -> Int in
            body.withUnsafeBytes { input -> Int in
                guard let dst = out.bindMemory(to: UInt8.self).baseAddress,
                      let src = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                // One byte of room past the length: a stream that inflates longer is refused.
                return compression_decode_buffer(dst, textBytes + 1, src, body.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == textBytes else { return nil }
        text.count = textBytes
        return text
        #else
        return nil
        #endif
    }
}
