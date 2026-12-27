import Foundation

/// Email redaction shared by detection, the CodeRouter client boundary and
/// the socket outputs. Deliberately broad: any run of non-space characters
/// (a quoted part counts as one run, spaces included) that holds an `@`,
/// a full-width `＠` or a URL-encoded `%40` is treated
/// as an email, whatever its script, quoting or domain form
/// (`jörg@bücher.de`, `"john doe"@example.com`, `user@[10.0.0.1]`). Such a
/// run becomes `j…@b…`: at most one character on each side, and every `@`
/// in the output follows `…`, so the output never matches an email.
enum EmailRedaction {
    /// `@`, full-width `＠`, small `﹫`, and the URL-encoded forms. Found
    /// by literal (scalar-level) search, so an `@` followed by a combining
    /// mark still counts.
    static let markers = ["@", "\u{FF20}", "\u{FE6B}", "%40", "%2540"]

    static func containsEmail(_ text: String) -> Bool {
        EmailRedactionScanner().containsEmail(text)
    }

    /// A non-JSON body with HTML or JSON escapes of `@` decoded first, so
    /// `someone&#64;example.com` is redacted like `someone@example.com`.
    static func redactEmails(inBody text: String) -> String {
        EmailRedactionScanner().redactEmails(inBody: text)
    }

    /// Every email-like run inside `text` shortened; the rest unchanged.
    static func redactEmails(in text: String) -> String {
        EmailRedactionScanner().redactEmails(in: text)
    }

    /// An identity as a display: an email becomes `s…@e…` (the whole
    /// value, spaces included, counts as one), anything else its first
    /// character and `…`. Never the full local part or domain.
    static func redact(identity: String) -> String {
        EmailRedactionScanner().redact(identity: identity)
    }

    /// `(someone@example.com).` -> `(s…@e…).`; quotes are dropped, so the
    /// output toggles no quoted run and redacting again changes nothing.
    static func shorten(run: String, keepingPunctuation: Bool = true) -> String {
        EmailRedactionScanner().shorten(run: run, keepingPunctuation: keepingPunctuation)
    }
}

extension String {
    /// This text with every email-like run shortened (`someone@example.com`
    /// -> `s…@e…`); see `EmailRedaction`. For callers outside this module
    /// that pass account data on (for example app operations).
    public func redactingEmails() -> String { EmailRedaction.redactEmails(in: self) }
}
