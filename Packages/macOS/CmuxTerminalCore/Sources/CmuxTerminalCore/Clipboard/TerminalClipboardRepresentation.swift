/// One textual MIME representation supplied by the terminal runtime for a
/// single clipboard write.
public struct TerminalClipboardRepresentation: Equatable, Sendable {
    /// The MIME type, optionally including parameters such as a text charset.
    ///
    /// The pasteboard service maps `text/plain`, `text/html`, and `text/rtf`
    /// to their native pasteboard types and preserves other identifiers.
    public let mimeType: String

    /// The UTF-8-decoded textual payload for this representation.
    public let string: String

    /// Creates a textual clipboard representation.
    ///
    /// - Parameters:
    ///   - mimeType: The MIME type, with optional parameters.
    ///   - string: The decoded textual payload.
    public init(mimeType: String, string: String) {
        self.mimeType = mimeType
        self.string = string
    }
}

extension Collection where Element == TerminalClipboardRepresentation {
    /// The number of characters a plain-text paste of this write inserts:
    /// the `text/plain` payload's, or the first payload's when none is plain.
    public var copiedCharacterCount: Int {
        let pasted = first(where: { terminalClipboardMIMETypeIsPlain($0.mimeType) }) ?? first
        return pasted?.string.count ?? 0
    }
}
