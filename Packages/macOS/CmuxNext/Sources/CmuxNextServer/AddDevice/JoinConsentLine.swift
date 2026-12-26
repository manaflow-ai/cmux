import Foundation

/// Why Settings > Devices has no consent record it may change: each way the page ends up without
/// one, with its own line on the page (``JoinConsentModel/pageData()``) and in the app's log.
public nonisolated enum JoinConsentUnread: Equatable, Sendable, CustomStringConvertible {
    /// No acpmux runs for this app: no socket at `path`, or the app has none (a mock agent host).
    case notRunning(path: String?)
    /// The app refused the acpmux on its socket, or could not connect (the refusal's words).
    case refused(String)
    /// The acpmux connected but never answered `initialize` before the deadline, or closed.
    case noAnswer
    /// The acpmux on the socket is another install's that predates the person challenge (`path`).
    case olderDaemon(path: String)
    /// The acpmux has no `machine-consent-v1`.
    case unsupported
    /// `_acpmux/machine_consent_get` failed (acpmux's words, when it gave any).
    case readFailed(String?)
    /// The record was read, but acpmux did not take this app's person proof, so nothing can change:
    /// `foreignPath` is the other install's acpmux that answers on this app's socket (the app never
    /// proves there), nil for this app's own one without its key (`why`).
    case notProven(foreignPath: String?, why: String)

    public var description: String {
        switch self {
        case .notRunning(let path): "no acpmux runs at \(path ?? "(no acpmux for this app)")"
        case .refused(let why): "the acpmux on the socket was refused: \(why)"
        case .noAnswer: "acpmux did not answer initialize"
        case .olderDaemon(let path): "the acpmux on the socket is \(path), which predates the person challenge"
        case .unsupported: "acpmux has no machine-consent-v1"
        case .readFailed(let why): "machine_consent_get failed: \(why ?? "no record in its answer, or the line closed")"
        case .notProven(let path?, let why): "read from \(path), not the acpmux this app runs, so it is not proven the person's: \(why)"
        case .notProven(nil, let why): "acpmux did not take this app's person proof: \(why)"
        }
    }

    /// The line for `surface`'s group: the shared ones say Mac Screen is refused, which is not the browsers' news.
    func pageText(for surface: JoinConsentSurface) -> String {
        guard surface == .signedInBrowsers else { return pageText }
        return switch self {
        case .notRunning, .refused, .noAnswer, .readFailed: JoinConsentStrings.browsersUnread
        case .olderDaemon, .unsupported, .notProven: pageText
        }
    }

    /// The page's line for it.
    var pageText: String {
        switch self {
        case .notRunning: JoinConsentStrings.notRunning
        case .refused: JoinConsentStrings.refusedDaemon
        case .noAnswer: JoinConsentStrings.noAnswer
        case .olderDaemon: JoinConsentStrings.olderDaemon
        case .unsupported: JoinConsentStrings.unsupported
        case .readFailed: JoinConsentStrings.unread
        case .notProven(let path?, _): JoinConsentStrings.otherDaemon(path)
        case .notProven(nil, _): JoinConsentStrings.notProven
        }
    }
}

/// What ``JoinConsentServices/open`` got: a line, or why there is none.
public enum JoinConsentOpen {
    case line(any JoinConsentLine)
    case failed(JoinConsentUnread)
}

/// One connection to this Mac's acpmux for the consent record (the app's ``AcpmuxPersonLine``). acpmux
/// changes it only for a connection proven as the person, as `_acpmux/pair_set`'s Full access does.
@MainActor
public protocol JoinConsentLine: AnyObject {
    var isPerson: Bool { get }
    /// Why ``isPerson`` is false (a ``JoinConsentUnread/notProven(foreignPath:why:)``); nil when it is not.
    var notProven: JoinConsentUnread? { get }
    /// acpmux's words for the last failed ``read()``, when it gave any.
    var readError: String? { get }
    /// acpmux announced `machine-consent-v1`: it keeps the record and answers the two calls below.
    var supportsConsent: Bool { get }
    /// `_acpmux/machine_consent_get`; nil when it failed.
    func read() async -> JoinConsentRecord?
    /// `_acpmux/machine_consent_set`: the record acpmux holds after it, nil when it did not take it.
    /// SECURITY: a grant comes with its `ticket`, and the line writes its bytes only through
    /// ``JoinConsentGrantTicket/write(_:)``, on the queue that writes the socket; a stale ticket sends
    /// nothing and answers nil. A revoke has none.
    func set(_ surface: JoinConsentSurface, granted: Bool, ticket: JoinConsentGrantTicket?) async -> JoinConsentRecord?
    func close()
}

extension JoinConsentLine {
    public var notProven: JoinConsentUnread? { isPerson ? nil : .notProven(foreignPath: nil, why: "not the person's") }
    public var readError: String? { nil }
}
