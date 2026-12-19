import Foundation

/// Why a browser tab on this iPhone couldn't show an HTML file of its Mac
/// (`file:///…/report.html`, read over the link). Each case is worded by its card
/// (`NativeBrowserProblemCopy`): the reason shown is the reason it failed, never a
/// sentence parsed back out of another error's text.
public enum MacFileFailure: Equatable, Sendable {
    /// No file at that path on the Mac: moved, renamed or deleted.
    case missing
    /// The file is there but cmux on the Mac can't read it (macOS privacy, permissions).
    case unreadable
    /// No link to the Mac.
    case offline
    /// The Mac's cmux predates reading files for the phone.
    case macOutdated
    /// The Mac stopped sending mid-read.
    case stalled
    /// Read, but too large or not text to show as a page here.
    case notText
    /// Anything else, in the error's own displayable words (empty: none).
    case other(String)

    /// The failure an error says, when it is one the reader classified (`MacFileReadError`).
    /// No link (`MacHTMLUnavailable`) and a read that ended because the link went away
    /// (`CancellationError` outside a cancelled task) are offline.
    public init(_ error: any Error) {
        switch error {
        case let error as MacFileReadError: self = error.failure
        case is MacHTMLUnavailable, is CancellationError: self = .offline
        default: self = .other((error as? any LocalizedError)?.errorDescription ?? "")
        }
    }
}

/// A Mac file read's failure, classified by the reader (the app maps the link's
/// file reader's reasons into it), so the card never guesses from text.
public struct MacFileReadError: Error, LocalizedError, Equatable {
    public var failure: MacFileFailure
    public var message: String

    public init(_ failure: MacFileFailure, message: String = "") {
        self.failure = failure
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// No link reads the Mac's files now.
struct MacHTMLUnavailable: Error {}
