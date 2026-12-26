import CmuxMobileArtifacts
import enum CmuxMobileModel.UserFacingError
import Foundation

/// Why a browser tab on this iPhone couldn't show a Mac file's page (`file:///…/report.html`,
/// served by `MacFileSchemeHandler` over the link). Each case is worded by its card
/// (`NativeBrowserProblemCopy`): the reason shown is the Mac's refusal code, never a sentence
/// parsed back out of another error's text.
public enum MacFileFailure: Equatable, Sendable {
    /// No file at that path on the Mac: moved, renamed or deleted (`not_found`).
    case missing
    /// The file is there but cmux on the Mac may not read it: file permissions or a macOS
    /// privacy denial at open (`unreadable`, EACCES/EPERM).
    case unreadable
    /// A folder macOS protects that cmux holds no grant for (`privacy`): the Mac's sentence names
    /// the folder and the exact setting.
    case privacy(String)
    /// Outside what the Mac shares with this iPhone (`forbidden`: an older Mac's workspace roots).
    case notShared
    /// No link to the Mac came up.
    case offline
    /// The Mac's cmux predates reading files for the phone (`unknown_service`).
    case macOutdated
    /// The Mac stopped sending mid-read (asleep, link gone quiet).
    case stalled
    /// Anything else, in the Mac's or the reader's own words (empty: none).
    case other(String)

    /// The failure a refusal's code says.
    public init(refusal: MacFileRefusal) {
        switch refusal.code {
        case "not_found", "not_a_folder": self = .missing
        case "unreadable": self = .unreadable
        case "privacy": self = .privacy(refusal.message)
        case "forbidden": self = .notShared
        case MacFileRefusal.noLink, "no-link": self = .offline
        case "unknown_service": self = .macOutdated
        case MacFileRefusal.stalled, "timeout", "dropped", "closed": self = .stalled
        // The Mac's sentence, never a dump of codes.
        default: self = .other(UserFacingError.displayable(refusal.message) ?? "")
        }
    }

    /// The failure a page's navigation error carries: the handler's error (its `code`), else
    /// whatever the error says about itself.
    public init(_ error: any Error) {
        if let refusal = error as? MacFileRefusal {
            self.init(refusal: refusal)
            return
        }
        let error = error as NSError
        if let code = error.userInfo["code"] as? String {
            self.init(refusal: MacFileRefusal(code: code, message: error.localizedDescription))
        } else {
            self = .other(UserFacingError.message(error, fallback: ""))
        }
    }
}
