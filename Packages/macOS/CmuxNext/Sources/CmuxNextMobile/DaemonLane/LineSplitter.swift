public import Foundation

/// Splits a byte stream into newline-terminated lines with a length cap.
///
/// A line longer than `maximumLineBytes` is a protocol violation: the caller
/// closes the lane rather than buffering without bound.
public struct LineSplitter: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case lineTooLong(limit: Int)
    }

    public let maximumLineBytes: Int
    private var buffer = Data()

    public init(maximumLineBytes: Int) {
        self.maximumLineBytes = maximumLineBytes
    }

    /// Appends `chunk` and returns every completed line without its `\n`
    /// (a trailing `\r` is kept; v12 never sends one).
    public mutating func append(_ chunk: Data) throws(Failure) -> [Data] {
        let limit = maximumLineBytes
        let sourceIsBuffer: Bool
        if buffer.isEmpty {
            sourceIsBuffer = false
        } else {
            buffer.append(chunk)
            sourceIsBuffer = true
        }
        let scan: Result<([Data], Int), Failure> = (sourceIsBuffer ? buffer : chunk).withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return .success(([], 0)) }
            let total = raw.count
            var lines: [Data] = []
            var start = 0
            while start < total {
                guard let hit = memchr(base.advanced(by: start), 0x0A, total - start) else { break }
                let newline = base.distance(to: hit)
                let length = newline - start
                if length > limit { return .failure(.lineTooLong(limit: limit)) }
                if length > 0 {
                    lines.append(Data(bytes: base.advanced(by: start), count: length))
                }
                start = newline + 1
            }
            if total - start > limit { return .failure(.lineTooLong(limit: limit)) }
            return .success((lines, start))
        }
        let (lines, consumed) = try scan.get()
        if sourceIsBuffer {
            if consumed == buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else if consumed > 0 {
                buffer.removeSubrange(0..<consumed)
            }
        } else if consumed < chunk.count {
            buffer = chunk.subdata(in: consumed..<chunk.count)
        }
        return lines
    }
}
