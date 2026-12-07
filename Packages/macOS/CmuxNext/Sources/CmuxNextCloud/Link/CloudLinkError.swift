public import Foundation

/// Why a Cloud link has no socket. The App shows the localized text
/// (`CloudStrings.errorText`); ``description`` is the same in English for
/// logs and any caller that prints the error, never a Swift dump.
public enum CloudLinkError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    /// The link went down or its connection ended; it connects again on a click.
    case disconnected(reason: String)
    /// The backend revoked the link.
    case revoked(reason: String)
    /// This Mac's connection helper (`cmux link`) is not running or did not
    /// answer (`cmux.cloud.link_unavailable`).
    case helperNotRunning(reason: String)
    /// The answer named a socket that is not an owner-only socket of this user.
    case unsafeSocket(String)
    /// Other users can enter the link socket's directory (`parent` false) or
    /// change one of its parents (`parent` true) at `path`, so the app does
    /// not connect: `chmod` fixes it.
    case openDirectory(path: String, parent: Bool)
    /// The answer is not a carrier of the asked machine, or names no socket.
    case invalidAnswer(String)
    /// The machine's carrier is in `state` (the Cloud server's word), not `up`.
    case notUp(state: String)
    /// The op failed with the app server's error code.
    case failed(code: String, message: String)
    /// This Mac's connection helper (`cmux carrier serve`) refused to start, at the step `code`, for a
    /// reason another connect cannot change (`handshake`: it has no device key, such as a Keychain that
    /// refused it). A wait for the link ends on it instead of connecting again (``endsWaits(_:)``).
    case helperRefused(code: String, message: String)
    /// This resolver is not available yet.
    case unsupported

    public var description: String {
        switch self {
        case .disconnected(let reason): "Disconnected from the Cloud machine\(Self.because(reason)). Click Connect to connect again."
        case .revoked(let reason): "Access to this Cloud machine was revoked\(Self.because(reason)). Click Connect to connect again."
        case .helperNotRunning(let reason):
            "The Cloud connection helper is not running on this Mac\(Self.because(reason)). Click Connect to start it."
        case .openDirectory(let path, let parent):
            "cmux didn't connect because other users can open \(path). Run `\(Self.chmodFix(path: path, parent: parent))`, then click Connect."
        case .unsafeSocket(let detail), .invalidAnswer(let detail):
            "cmux didn't connect: the Cloud app's answer for this machine failed a safety check (\(detail)). Click Connect to try again."
        case .notUp(let state): "The machine's connection isn't ready yet (\(state)). Click Connect to try again."
        // An empty message leaves only the server's code (`cmux.cloud.x`), which says nothing to a person: the log keeps it.
        case .failed(_, let message), .helperRefused(_, let message):
            "Could not connect to the Cloud machine\(Self.because(message)). Click Connect to try again."
        case .unsupported: "This version of cmux can't connect to the Cloud machine this way. Update cmux, then click Connect."
        }
    }

    public var errorDescription: String? { description }

    /// A failure no new connect can change (``helperRefused(code:message:)``): a wait for the link ends
    /// on it with its reason rather than connecting again until its deadline.
    public static func endsWaits(_ error: any Error) -> Bool {
        if case .helperRefused? = error as? CloudLinkError { return true }
        return false
    }

    /// Why a connect failed, in the link's own words and without the next step ("Click Connect"), for a
    /// start or a move that says it in its own sentence. Nil when the error says nothing more than that.
    public static func failureReason(_ error: any Error) -> String? {
        let reason: String
        switch error as? CloudLinkError {
        // A bare code (`cmux.cloud.x`) says nothing to a person: no reason, and the sentence stands alone.
        case .failed(_, let message)?: reason = message
        // The helper's own words without its step's name (`handshake: ...`), which says nothing to a person.
        case .helperRefused(let code, let message)?:
            reason = message.hasPrefix(code + ": ") ? String(message.dropFirst(code.count + 2)) : message
        case .helperNotRunning(let why)?: reason = why
        case .notUp(let state)?: reason = state
        case .disconnected?, nil: return droppedReason(error)
        case .revoked(let why)?: reason = why
        case .unsafeSocket(let detail)?, .invalidAnswer(let detail)?: reason = detail
        case .openDirectory?, .unsupported?: return nil
        }
        var trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix(".") { trimmed.removeLast() }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The link went down or was revoked: a machine that ran lost it. Any
    /// other error (a provider's refusal, a failed check) is not a drop.
    public static func isDrop(_ error: any Error) -> Bool {
        switch error as? CloudLinkError {
        case .disconnected?, .revoked?: true
        default: false
        }
    }

    /// The command that closes an ``openDirectory(path:parent:)``: the socket
    /// folder to owner-only, a parent to not writable by others.
    public static func chmodFix(path: String, parent: Bool) -> String {
        "chmod \(parent ? "go-w" : "700") \(shellQuoted(path))"
    }

    /// `path` as one shell word: bare when it is only safe characters, else in single quotes.
    static func shellQuoted(_ path: String) -> String {
        let safe = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+")
        if !path.isEmpty, path.allSatisfy(safe.contains) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// " (reason)", or nothing for an empty reason.
    private static func because(_ reason: String) -> String { reason.isEmpty ? "" : " (\(reason))" }

    /// Why a dropped link ended, as a person reads it: a `.disconnected`'s reason, or another error's
    /// description. Nil for none, or only a state word (`disconnected`, or the `down` a reasonless
    /// `cloud.link.changed` carries), which adds nothing to the sentence. A NEXT Nightly's Cloud chat
    /// read only "Disconnected" with nothing logged (2026-11-05).
    public static func droppedReason(_ error: any Error) -> String? {
        var reason: String
        switch error as? CloudLinkError {
        case .disconnected(let why)?: reason = why
        case nil: reason = (error as? any LocalizedError)?.errorDescription ?? ""
        default: return nil
        }
        reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while reason.hasSuffix(".") { reason.removeLast() }
        return reason.isEmpty || stateWords.contains(reason.lowercased()) ? nil : reason
    }

    /// The words a drop carries when it has no reason of its own.
    static let stateWords: Set<String> = ["disconnected", CloudLinkChange.State.down.rawValue]
}

extension CloudLinkError {
    /// `carrier supervise`'s error object (`{"kind":…}`, cmux-tui `carrier/supervise_wire.rs`); nil for a kind it
    /// does not name.
    init?(wire object: [String: Any]) {
        let text = { (key: String) in object[key] as? String ?? "" }
        switch object["kind"] as? String {
        case "disconnected": self = .disconnected(reason: text("reason"))
        case "revoked": self = .revoked(reason: text("reason"))
        case "helper_not_running": self = .helperNotRunning(reason: text("reason"))
        case "unsafe_socket": self = .unsafeSocket(text("detail"))
        case "open_directory": self = .openDirectory(path: text("path"), parent: object["parent"] as? Bool ?? false)
        case "invalid_answer": self = .invalidAnswer(text("detail"))
        case "not_up": self = .notUp(state: text("state"))
        case "failed": self = .failed(code: text("code"), message: text("message"))
        case "helper_refused": self = .helperRefused(code: text("code"), message: text("message"))
        case "unsupported": self = .unsupported
        default: return nil
        }
    }

    /// This error as ``init(wire:)`` reads it.
    var wire: [String: Any] {
        switch self {
        case .disconnected(let reason): ["kind": "disconnected", "reason": reason]
        case .revoked(let reason): ["kind": "revoked", "reason": reason]
        case .helperNotRunning(let reason): ["kind": "helper_not_running", "reason": reason]
        case .unsafeSocket(let detail): ["kind": "unsafe_socket", "detail": detail]
        case .openDirectory(let path, let parent): ["kind": "open_directory", "path": path, "parent": parent]
        case .invalidAnswer(let detail): ["kind": "invalid_answer", "detail": detail]
        case .notUp(let state): ["kind": "not_up", "state": state]
        case .failed(let code, let message): ["kind": "failed", "code": code, "message": message]
        case .helperRefused(let code, let message): ["kind": "helper_refused", "code": code, "message": message]
        case .unsupported: ["kind": "unsupported"]
        }
    }
}
