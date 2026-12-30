public import Foundation

/// Reads one stack out of an `MXCallStackTree.jsonRepresentation()`.
///
/// It reads five keys of each frame (`binaryName`, `binaryUUID`, `offsetIntoBinaryTextSegment`,
/// `sampleCount`, `subFrames`) and the thread flag `threadAttributed`; nothing else of the
/// payload is read. A root frame is the innermost frame and `subFrames` are its callers, so the
/// result is innermost first: the attributed thread's stack (a hang's main thread), else the
/// heaviest root, following the heaviest caller (largest `sampleCount`) at each level.
public nonisolated struct CallStackTreeReader: Sendable {
    /// One frame as MetricKit wrote it. Its text is untrusted: only ``ImageClassifier`` turns it
    /// into a ``HangReportFrame``.
    public struct RawFrame: Sendable, Equatable {
        /// MetricKit's `binaryName` (untrusted text).
        public var binaryName: String?
        /// MetricKit's `binaryUUID`.
        public var binaryUUID: String?
        /// The offset into the image's `__TEXT` segment.
        public var offset: UInt64?

        /// Makes the value from its parts.
        public init(binaryName: String?, binaryUUID: String?, offset: UInt64?) {
            self.binaryName = binaryName
            self.binaryUUID = binaryUUID
            self.offset = offset
        }
    }

    private let validator = HangReportByteValidator()

    /// Makes the value from its parts.
    public init() {}

    /// The stack in `json`, innermost first and at most `limit` frames; empty when it does not parse.
    public func stack(_ json: Data, limit: Int = HangSample.maxFrames) -> [RawFrame] {
        guard !json.isEmpty else { return [] }
        let validator = self.validator
        return json.withUnsafeBytes { raw -> [RawFrame] in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress else { return [] }
            var parser = CallStackTreeFastParser(base: base, count: buf.count, validator: validator)
            return parser.parse(limit: limit)
        }
    }
}
