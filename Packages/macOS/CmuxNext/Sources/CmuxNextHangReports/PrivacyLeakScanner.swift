public import Foundation

/// The last check before a report leaves the Mac: walks every key and string value of the encoded
/// JSON and lists each one that could carry private data. A report with any finding is not sent.
///
/// A string may hold only letters, digits, space and `. _ + ( ) -` (so no path, email, URL,
/// address, time, assignment or quote), at most 128 characters, no run of 32 or more letters and
/// digits that mixes both (a token), and none of ``forbiddenTerms`` (the user's names, home
/// folder, host name), compared case-insensitively. A finding names the JSON path only, never
/// the value.
///
/// ```swift
/// let findings = PrivacyLeakScanner(forbiddenTerms: ImageClassifier.personalTerms()).findings(in: body)
/// guard findings.isEmpty else { return .refused(findings) }
/// ```
public nonisolated struct PrivacyLeakScanner: Sendable {
    /// What a string looked like.
    public enum Kind: String, Sendable, Equatable {
        case notJSON
        case unsafeCharacter
        case tooLong
        case token
        case personalTerm
    }

    /// One finding: where, and what it looked like.
    public struct Finding: Sendable, Equatable, CustomStringConvertible {
        /// Where in the JSON (never the value).
        public var path: String
        /// How long it was.
        public var kind: Kind
        /// The finding as a log line (kind and path only).
        public var description: String { "\(kind.rawValue) at \(path)" }
    }

    /// The longest string a report may hold.
    public static let maxStringLength = 128

    private let rawForbiddenTerms: @Sendable () -> [String]
    private let validator = HangReportByteValidator()

    /// - Parameter forbiddenTerms: Words no string may hold (``ImageClassifier/personalTerms()``);
    ///   terms under 4 letters, and words of the report's own vocabulary, are ignored. Read at
    ///   each scan, never at init: the app passes a value computed once off the main thread.
    public init(forbiddenTerms: @autoclosure @escaping @Sendable () -> [String]) {
        self.rawForbiddenTerms = forbiddenTerms
    }

    /// Every finding in `json` (empty: safe to send).
    public func findings(in json: Data) -> [Finding] {
        guard !json.isEmpty else { return [Finding(path: "$", kind: .notJSON)] }
        let validator = self.validator
        let provider = self.rawForbiddenTerms
        return json.withUnsafeBytes { raw -> [Finding] in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress else { return [Finding(path: "$", kind: .notJSON)] }
            var scanner = PrivacyLeakJSONScanner(base: base, count: buf.count, validator: validator, rawTermsProvider: provider)
            guard scanner.parseDocument() else { return [Finding(path: "$", kind: .notJSON)] }
            return scanner.findings
        }
    }

    /// What is wrong with `text`, nil when it may be sent.
    func kind(of text: String, personal: Bool = true) -> Kind? {
        let validator = self.validator
        let fast: Kind?? = text.utf8.withContiguousStorageIfAvailable { buf -> Kind?? in
            let len = buf.count
            guard let ptr = buf.baseAddress else { return .some(nil) }
            var i = 0
            while i < len {
                let b = ptr[i]
                if b >= 0x80 || b == 0x0D { return nil }
                i &+= 1
            }
            if len > Self.maxStringLength { return .some(.tooLong) }
            i = 0
            while i < len {
                if !validator.isSafeReportByte(ptr[i]) { return .some(.unsafeCharacter) }
                i &+= 1
            }
            if len == 36 && validator.isUUID(utf8: buf) { return .some(nil) }
            if len >= 32 && validator.hasTokenRun(asciiUTF8: buf) { return .some(.token) }
            if personal && validator.containsForbiddenTerm(asciiUTF8: buf, rawTerms: rawForbiddenTerms()) {
                return .some(.personalTerm)
            }
            return .some(nil)
        } ?? nil
        if let fast { return fast }
        if text.count > Self.maxStringLength { return .tooLong }
        return .unsafeCharacter
    }

    /// A run of 32 or more letters and digits holding both.
    static func hasTokenRun(_ text: String) -> Bool {
        let validator = HangReportByteValidator()
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            for b in buf where b >= 0x80 { return nil }
            return validator.hasTokenRun(asciiUTF8: buf)
        } ?? nil
        if let fast { return fast }
        var length = 0
        var letters = false
        var digits = false
        for character in text {
            if character.isASCII && (character.isLetter || character.isNumber) {
                length += 1
                letters = letters || character.isLetter
                digits = digits || character.isNumber
                if length >= 32 && letters && digits { return true }
            } else {
                length = 0
                letters = false
                digits = false
            }
        }
        return false
    }
}
