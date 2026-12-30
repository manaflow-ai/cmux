import Foundation
import CmuxNextCompat

/// One `loopback-*` event line.
enum LoopbackForwardEvent: Sendable, Equatable {
    case data(stream: UInt64, bytes: Data)
    case credit(stream: UInt64, bytes: Int)
    case eof(stream: UInt64)
    case closed(stream: UInt64, error: String?)

    var stream: UInt64 {
        switch self {
        case .data(let stream, _), .credit(let stream, _), .eof(let stream), .closed(let stream, _): stream
        }
    }

    /// nil for other events and malformed lines.
    static func decode(name: String, line: Data) -> LoopbackForwardEvent? {
        LoopbackForwardWireScanner.decode(name: name, line: line)
    }
}

/// Encodes the id-less, reply-less stream lines (no newline).
enum LoopbackForwardLine {
    static func data(stream: UInt64, bytes: Data) -> Data {
        LoopbackForwardWireScanner.encodeData(stream: stream, bytes: bytes)
    }

    static func credit(stream: UInt64, bytes: Int) -> Data {
        LoopbackForwardWireScanner.encodeCredit(stream: stream, bytes: bytes)
    }

    static func shutdown(stream: UInt64) -> Data {
        LoopbackForwardWireScanner.encodeShutdown(stream: stream)
    }

    static func close(stream: UInt64) -> Data {
        LoopbackForwardWireScanner.encodeClose(stream: stream)
    }
}
