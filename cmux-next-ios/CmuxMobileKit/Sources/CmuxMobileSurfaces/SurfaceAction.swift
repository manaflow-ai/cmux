import Foundation

/// Everything a glanceable surface can ask the app to do. The Live Activity's buttons send
/// one of these (and CarPlay or Siri can too); the app performs it with the same code a
/// notification button or the chat uses (`SurfaceActionPerformer`).
///
/// An answer names the ask only by its `eventID`: the app builds the reply from the
/// notification that came with it, through the push trust gate, so a surface never
/// carries anything a Mac would act on by itself.
public enum SurfaceAction: Codable, Sendable, Hashable {
    /// A message to Chief: a thread, or the Mac's (or Cloud's) Chief when nil.
    case messageChief(threadID: String?, macID: String?, text: String, dictated: Bool)
    /// A single-choice question's option, by index.
    case answer(eventID: String, option: Int)
    /// A free-text answer to a question, or a reply to a finished turn.
    case reply(eventID: String, text: String, dictated: Bool)
    case allow(eventID: String, always: Bool)
    case deny(eventID: String)
    /// Opens the app on a place (no answer is sent).
    case open(SurfaceRoute)

    /// The ask it answers, if any.
    public var eventID: String? {
        switch self {
        case .answer(let id, _), .reply(let id, _, _), .allow(let id, _), .deny(let id): id
        case .messageChief, .open: nil
        }
    }

    /// Short words for a log line (never the text itself).
    public var logName: String {
        switch self {
        case .messageChief(_, _, _, let dictated): dictated ? "chief.voice" : "chief.text"
        case .answer: "answer"
        case .reply(_, _, let dictated): dictated ? "reply.voice" : "reply.text"
        case .allow(_, let always): always ? "allow.always" : "allow.once"
        case .deny: "deny"
        case .open: "open"
        }
    }

    /// Text the person wrote or said, trimmed; nil when empty.
    public static func cleaned(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // The mailbox takes at most 4096 bytes of text (PROTOCOL.md "Reply mailbox").
        var out = trimmed
        while out.utf8.count > Self.maxTextBytes { out.removeLast() }
        return out
    }

    public static let maxTextBytes = 4096
}

/// Where `.open` lands.
public enum SurfaceRoute: Codable, Sendable, Hashable {
    case home
    case chief(threadID: String?)
    case agent(macID: String, sessionID: String)
    case ask(eventID: String)

    /// The app's own link for it (`cmux://`), opened by a widget's `Link` or `widgetURL`.
    public var url: URL {
        var components = URLComponents()
        components.scheme = "cmux"
        components.host = "surface"
        switch self {
        case .home:
            components.path = "/home"
        case .chief(let thread):
            components.path = "/chief"
            if let thread { components.queryItems = [URLQueryItem(name: "thread", value: thread)] }
        case .agent(let mac, let session):
            components.path = "/agent"
            components.queryItems = [URLQueryItem(name: "mac", value: mac), URLQueryItem(name: "session", value: session)]
        case .ask(let event):
            components.path = "/ask"
            components.queryItems = [URLQueryItem(name: "event", value: event)]
        }
        return components.url ?? URL(string: "cmux://surface/home")!
    }

    /// Reads a link `url` made; nil for any other.
    public init?(url: URL) {
        guard url.scheme == "cmux", url.host == "surface",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        func value(_ name: String) -> String? {
            components.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        switch components.path {
        case "/home": self = .home
        case "/chief": self = .chief(threadID: value("thread"))
        case "/agent":
            guard let mac = value("mac"), let session = value("session") else { return nil }
            self = .agent(macID: mac, sessionID: session)
        case "/ask":
            guard let event = value("event") else { return nil }
            self = .ask(eventID: event)
        default: return nil
        }
    }
}

/// How an action ended, as a surface tells the person.
public enum SurfaceActionResult: Codable, Sendable, Hashable {
    /// Delivered to the Mac (or Chief).
    case sent
    /// Held by the service until the Mac comes back.
    case queued
    /// The app opened to finish it.
    case opened
    /// Not sent; the message says why ("Open cmux to sign in.").
    case failed(String)

    public var succeeded: Bool {
        switch self {
        case .sent, .queued, .opened: true
        case .failed: false
        }
    }
}

/// The app's one performer. Surfaces that run in the app's process (App Intents, CarPlay)
/// call `SurfaceActions.perform`; the app sets `performer` at launch.
public protocol SurfaceActionPerformer: Sendable {
    func perform(_ action: SurfaceAction) async -> SurfaceActionResult
}

/// The registry the app fills once at launch.
public enum SurfaceActions {
    private static let box = PerformerBox()

    /// Set by the app's composition root; nil in an extension.
    public static var performer: (any SurfaceActionPerformer)? {
        get { box.value }
        set { box.value = newValue }
    }

    public static func perform(_ action: SurfaceAction) async -> SurfaceActionResult {
        guard let performer else {
            return .failed(String(localized: "Open cmux to finish this.", bundle: .module))
        }
        return await performer.perform(action)
    }
}

private final class PerformerBox: @unchecked Sendable { // crash-allow: lock-guarded
    private let lock = NSLock()
    private var stored: (any SurfaceActionPerformer)?

    var value: (any SurfaceActionPerformer)? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
