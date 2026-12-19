import Foundation
import Observation

/// The support chat's state: the thread as the service knows it, plus what the phone sent that the
/// service has not confirmed (the outbox, on disk). Polls `GET /v1/support/thread?after=` while the
/// screen shows (``run()``), and once more on a `support_reply` push (``replyNotification``).
///
/// - A message is identified twice: by the service's `id`, and by the `clientId` the phone gave it.
///   Merging is idempotent: a message seen again (a poll that overlaps the POST's answer, a retry the
///   service already took) replaces its copy, and a confirmed `clientId` leaves the outbox.
/// - The poll cursor (`after`) moves only with what a poll returned, never with a POST's answer: a
///   reply stored between the last poll and the person's message has a smaller id than the message,
///   and a cursor moved to the message would skip it.
/// - No connection: the message waits as `queued` and goes, in order, at the next poll that answers.
///   A refusal is `failed` and waits for Retry.
@MainActor
@Observable
public final class SupportChatStore {
    /// Posted (on the main thread) when a `support_reply` push arrives: the open chat polls at once.
    public static let replyNotification = Notification.Name("dev.cmux.mobile.supportChat.reply")

    public enum Phase: Equatable, Sendable {
        /// The first poll has not answered.
        case loading
        case ready
        /// `support_disabled`: the screen says so and offers nothing to send.
        case disabled
    }

    /// One row of the transcript, oldest first.
    public enum Row: Identifiable, Equatable, Sendable {
        case delivered(SupportMessage)
        case pending(SupportOutgoing)

        public var id: String {
            switch self {
            case .delivered(let message): "m-\(message.clientId ?? message.id)"
            case .pending(let item): "m-\(item.clientId)"
            }
        }

        public var isUser: Bool {
            switch self {
            case .delivered(let message): message.role == .user
            case .pending: true
            }
        }
    }

    /// The most messages `GET /v1/support/thread` returns at once (PROTOCOL.md "Support chat").
    static let pageSize = 200

    public private(set) var phase: Phase = .loading
    public private(set) var thread: SupportThreadPage.Thread?
    /// What the service holds, oldest first.
    public private(set) var messages: [SupportMessage] = []
    /// What the phone sent that the service has not confirmed, oldest first.
    public private(set) var outbox: [SupportOutgoing]
    /// The last poll could not reach the service: the banner shows, queued messages wait.
    public private(set) var isOffline = false
    /// The last poll's refusal (not offline), for the screen's footnote.
    public private(set) var lastError: String?
    /// Attachment bytes by the service's attachment id: fetched for the bubbles, or kept from the
    /// person's own send so their photo does not download again.
    public private(set) var attachmentData: [String: Data] = [:]
    /// The poll cursor: the id of the newest message a poll returned.
    public private(set) var cursor: String?

    private let client: any SupportChatClient
    private let storage: any SupportOutboxStorage
    let pollInterval: Duration
    @ObservationIgnored private var flushing = false
    @ObservationIgnored private var fetching: Set<String> = []
    /// A fixture's store never polls or sends: its state is the one it was built with.
    @ObservationIgnored var frozen = false

    public init(client: any SupportChatClient, storage: any SupportOutboxStorage, pollInterval: Duration = .seconds(4)) {
        self.client = client
        self.storage = storage
        self.pollInterval = pollInterval
        // A message the app died sending goes again: its clientId makes the second POST harmless.
        outbox = storage.load().map { item in
            var item = item
            if item.state == .sending { item.state = .queued }
            return item
        }
    }

    /// The transcript: delivered messages, then the outbox's (each outbox item once, never beside
    /// its own confirmed copy).
    public var rows: [Row] {
        let confirmed = Set(messages.compactMap(\.clientId))
        return messages.map(Row.delivered) + outbox.filter { !confirmed.contains($0.clientId) }.map(Row.pending)
    }

    /// The empty state: nothing delivered and nothing waiting.
    public var isEmpty: Bool { messages.isEmpty && outbox.isEmpty }

    // MARK: Polling

    /// Polls while the calling task runs (the screen's `.task`): now, then every ``pollInterval``.
    public func run() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: pollInterval)
        }
    }

    /// One poll: new messages after the cursor, then the queued messages if the service answered.
    public func refresh() async {
        guard !frozen, phase != .disabled else { return }
        do {
            // The service returns at most a page (200) at a time: a full page means more wait after it.
            var pages = 0
            while true {
                let page = try await client.thread(after: cursor)
                if let thread = page.thread { self.thread = thread }
                merge(page.messages, advancesCursor: true)
                pages += 1
                guard page.messages.count >= Self.pageSize, pages < 20 else { break }
            }
            phase = .ready
            isOffline = false
            lastError = nil
        } catch {
            switch SupportChatFailure.classify(error) {
            case .offline:
                isOffline = true
                if phase == .loading, !messages.isEmpty || !outbox.isEmpty { phase = .ready }
            case .disabled:
                phase = .disabled
                return
            case .refused(let message):
                lastError = message
            }
            // An offline first poll still shows the outbox and the composer.
            if phase == .loading { phase = .ready }
            return
        }
        await flushQueued()
    }

    /// Takes in messages from a poll or a POST's answer. Idempotent by `id`; a `clientId` the
    /// outbox holds leaves it. `advancesCursor`: only a poll moves the cursor (see the type's note).
    func merge(_ incoming: [SupportMessage], advancesCursor: Bool) {
        guard !incoming.isEmpty else { return }
        var delivered = messages
        var outbox = self.outbox
        for message in incoming {
            if let clientId = message.clientId, let index = outbox.firstIndex(where: { $0.clientId == clientId }) {
                keepLocalBytes(of: outbox[index], as: message)
                outbox.remove(at: index)
            }
            if let index = delivered.firstIndex(where: { $0.id == message.id }) {
                delivered[index] = message
            } else if let clientId = message.clientId, let index = delivered.firstIndex(where: { $0.clientId == clientId }) {
                delivered[index] = message
            } else {
                delivered.append(message)
            }
        }
        messages = delivered
        if outbox != self.outbox {
            self.outbox = outbox
            storage.save(outbox)
        }
        if advancesCursor, let last = incoming.last { cursor = last.id }
    }

    /// The person's own attachment bytes, kept under the ids the service gave them.
    private func keepLocalBytes(of item: SupportOutgoing, as message: SupportMessage) {
        for (local, stored) in zip(item.attachments, message.attachments) where attachmentData[stored.id] == nil {
            attachmentData[stored.id] = local.data
        }
    }

    // MARK: Sending

    /// Sends a new message. Empty text sends nothing (the service takes no message without text).
    public func send(body: String, attachments: [SupportOutgoingAttachment] = []) async {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let item = SupportOutgoing(body: text, attachments: attachments, state: isOffline ? .queued : .sending)
        outbox.append(item)
        storage.save(outbox)
        guard !isOffline else { return }
        await deliver(item.clientId)
    }

    /// Retry on a failed (or queued) bubble.
    public func retry(_ clientId: String) async {
        guard outbox.contains(where: { $0.clientId == clientId }) else { return }
        await deliver(clientId)
    }

    /// Removes a message that was not delivered (the failed bubble's Delete).
    public func discard(_ clientId: String) {
        outbox.removeAll { $0.clientId == clientId }
        storage.save(outbox)
    }

    /// Every queued message, oldest first, after a poll answered (reconnect). One flush at a time,
    /// so order holds; it stops at the first one that finds the service gone again.
    func flushQueued() async {
        guard !flushing, !frozen else { return }
        flushing = true
        defer { flushing = false }
        while let next = outbox.first(where: { $0.state == .queued }) {
            await deliver(next.clientId)
            if isOffline { return }
        }
    }

    private func deliver(_ clientId: String) async {
        guard !frozen, let item = outbox.first(where: { $0.clientId == clientId }) else { return }
        setState(.sending, of: clientId)
        do {
            let stored = try await client.send(item)
            isOffline = false
            merge([stored], advancesCursor: false)
        } catch {
            switch SupportChatFailure.classify(error) {
            case .offline:
                isOffline = true
                setState(.queued, of: clientId)
            case .disabled:
                phase = .disabled
                setState(.failed(String(localized: "mobile.supportChat.error.disabled", defaultValue: "Support chat isn't available right now.", bundle: .module)), of: clientId)
            case .refused(let message):
                setState(.failed(message), of: clientId)
            }
        }
    }

    private func setState(_ state: SupportOutgoing.State, of clientId: String) {
        guard let index = outbox.firstIndex(where: { $0.clientId == clientId }), outbox[index].state != state else { return }
        outbox[index].state = state
        storage.save(outbox)
    }

    // MARK: Attachments

    /// Fetches a delivered attachment's bytes once (the bubble's thumbnail).
    public func loadAttachment(_ id: String) async {
        guard !frozen, attachmentData[id] == nil, !fetching.contains(id) else { return }
        fetching.insert(id)
        defer { fetching.remove(id) }
        if let data = try? await client.attachment(id: id) { attachmentData[id] = data }
    }

    // MARK: Fixtures

    /// A store holding exactly this state, which never polls or sends (the gallery's screenshots).
    static func fixed(messages: [SupportMessage], outbox: [SupportOutgoing], offline: Bool = false, phase: Phase = .ready,
                      attachmentData: [String: Data] = [:], client: any SupportChatClient) -> SupportChatStore {
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox(outbox))
        store.outbox = outbox
        store.messages = messages
        store.isOffline = offline
        store.phase = phase
        store.attachmentData = attachmentData
        store.frozen = true
        return store
    }
}
