import Foundation

// The in-app support chat's wire shapes (`/v1/support/*` on the mobile API) and what the phone keeps
// of a message it has not delivered yet. Foundation only: the store and its tests read them anywhere.

/// One attachment of a delivered message, as the service lists it; its bytes come from
/// `GET /v1/support/attachments/:id` (``SupportChatClient/attachment(id:)``).
public struct SupportAttachment: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var mime: String
    public var size: Int

    public init(id: String, name: String, mime: String, size: Int) {
        self.id = id
        self.name = name
        self.mime = mime
        self.size = size
    }

    public var isImage: Bool { mime.lowercased().hasPrefix("image/") }
}

/// One message of the thread: the person's (`user`) or the cmux team's (`support`).
public struct SupportMessage: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Hashable, Sendable { case user, support }

    public var id: String
    /// The id the phone gave the message when it sent it (idempotent sends); nil for support's.
    public var clientId: String?
    public var role: Role
    public var body: String
    public var attachments: [SupportAttachment]
    /// ISO 8601.
    public var createdAt: String

    public init(id: String, clientId: String? = nil, role: Role, body: String, attachments: [SupportAttachment] = [], createdAt: String) {
        self.id = id
        self.clientId = clientId
        self.role = role
        self.body = body
        self.attachments = attachments
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey { case id, clientId, role, body, attachments, createdAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        clientId = try c.decodeIfPresent(String.self, forKey: .clientId)
        // An unknown role (a later service's system line) reads as support's, never as the person's.
        role = Role(rawValue: (try? c.decode(String.self, forKey: .role)) ?? "") ?? .support
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        attachments = try c.decodeIfPresent([SupportAttachment].self, forKey: .attachments) ?? []
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}

/// `GET /v1/support/thread?after=<id>`: the thread and the messages after the cursor, oldest first.
public struct SupportThreadPage: Codable, Hashable, Sendable {
    public struct Thread: Codable, Hashable, Sendable {
        public var id: String
        public var status: String

        public init(id: String, status: String) {
            self.id = id
            self.status = status
        }
    }

    public var thread: Thread?
    public var messages: [SupportMessage]

    public init(thread: Thread?, messages: [SupportMessage]) {
        self.thread = thread
        self.messages = messages
    }
}

/// A file the person attached to a message not delivered yet: its bytes stay on the phone until it is.
public struct SupportOutgoingAttachment: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var mime: String
    public var data: Data

    public init(id: String = UUID().uuidString, name: String, mime: String, data: Data) {
        self.id = id
        self.name = name
        self.mime = mime
        self.data = data
    }

    public var isImage: Bool { mime.lowercased().hasPrefix("image/") }
}

/// A message the person sent that the service has not confirmed: kept on disk (``SupportOutbox``)
/// until it is, so it survives going offline and a relaunch.
public struct SupportOutgoing: Codable, Hashable, Sendable, Identifiable {
    public enum State: Codable, Hashable, Sendable {
        /// On its way now.
        case sending
        /// No connection: sent again on its own once the service answers.
        case queued
        /// The service refused it: the bubble offers Retry.
        case failed(String)
    }

    /// Also the idempotency key (`clientId`): a retry of a message the service already took
    /// returns that message rather than a second one.
    public var clientId: String
    public var body: String
    public var attachments: [SupportOutgoingAttachment]
    public var createdAt: Date
    public var state: State

    public var id: String { clientId }

    public init(clientId: String = UUID().uuidString.lowercased(), body: String, attachments: [SupportOutgoingAttachment] = [],
                createdAt: Date = Date(), state: State = .sending) {
        self.clientId = clientId
        self.body = body
        self.attachments = attachments
        self.createdAt = createdAt
        self.state = state
    }

    /// `POST /v1/support/messages`'s body.
    public var requestBody: [String: Any] {
        [
            "clientId": clientId,
            "body": body,
            "attachments": attachments.map { ["name": $0.name, "mime": $0.mime, "dataBase64": $0.data.base64EncodedString()] },
        ]
    }
}

/// Why a support call failed, as the chat treats it.
public enum SupportChatFailure: Error, Equatable, Sendable {
    /// No connection (or the service did not answer): retried on its own.
    case offline
    /// `404 {"error":"support_disabled"}`: the account or build has no support chat.
    case disabled
    /// The service refused the call: shown, retried only by the person.
    case refused(String)

    /// Sorts any error a client throws.
    public static func classify(_ error: any Error) -> SupportChatFailure {
        if let failure = error as? SupportChatFailure { return failure }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost,
                 .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff, .callIsActive, .secureConnectionFailed:
                return .offline
            default:
                return .refused(url.localizedDescription)
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return .offline }
        return .refused(error.localizedDescription)
    }
}

/// The support endpoints of the mobile API. The app's is `LiveSupportChatClient` (CmuxMobileShell), on
/// the same authenticated client as every other mobile API call; the gallery uses a fixture.
public protocol SupportChatClient: Sendable {
    /// `GET /v1/support/thread?after=<id>`. Throws ``SupportChatFailure/disabled`` on `support_disabled`.
    func thread(after: String?) async throws -> SupportThreadPage
    /// `POST /v1/support/messages`: the message as stored (the same one again for a known `clientId`).
    func send(_ message: SupportOutgoing) async throws -> SupportMessage
    /// `GET /v1/support/attachments/:id`: the attachment's bytes.
    func attachment(id: String) async throws -> Data
}

/// Where undelivered messages wait between launches.
public protocol SupportOutboxStorage: Sendable {
    func load() -> [SupportOutgoing]
    func save(_ items: [SupportOutgoing])
}

/// The outbox as one JSON file in Application Support (excluded from backups: it is a queue, not data).
public struct SupportOutbox: SupportOutboxStorage {
    public let url: URL

    public init(url: URL) { self.url = url }

    /// The account's outbox file: one per signed-in user, so a sign-out never sends one account's
    /// messages as another's.
    public static func file(userID: String) -> SupportOutbox {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let safe = userID.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        return SupportOutbox(url: base.appendingPathComponent("support-chat", isDirectory: true)
            .appendingPathComponent("outbox-\(safe).json"))
    }

    public func load() -> [SupportOutgoing] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([SupportOutgoing].self, from: data)) ?? []
    }

    public func save(_ items: [SupportOutgoing]) {
        if items.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(items) else { return }
        var directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// An outbox that lives only as long as the process (tests, the gallery).
public final class SupportMemoryOutbox: SupportOutboxStorage, @unchecked Sendable {
    // lint:allow lock -- a test and fixture double: load/save are synchronous and called from the main actor.
    private let lock = NSLock()
    private var items: [SupportOutgoing]

    public init(_ items: [SupportOutgoing] = []) { self.items = items }

    public func load() -> [SupportOutgoing] { lock.withLock { items } }
    public func save(_ items: [SupportOutgoing]) { lock.withLock { self.items = items } }
}
