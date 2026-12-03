import CmuxConversationCore
import CmuxDomain
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// What the bar under the conversation's header shows. Chief's connection state never gets a bar
/// (a kept conversation stays on screen as it is, and Send says "Not sent" when it can't), and
/// neither does an open question: Chief asks in its message, and a reply in the chat answers it.
enum ChiefBarItem: Equatable {
    /// Chief's newest turn failed: Try Again sends the message it was answering again.
    case failure(id: String, ChiefTurnFailure)
    /// The Mac is away and Chief reads its copy in Cloud: messages wait for the Mac.
    case macAway(reason: String)
}

/// One open Chief conversation: the port, the library's transcript store over it, and what the
/// screen's own chrome reads (the bar, the streaming reply, the header's name).
@MainActor
@Observable
final class ChiefConversationModel {
    let conversation: any ChiefConversation
    @ObservationIgnored let backend: ChiefConversationBackend
    /// The transcript: a bounded window of messages that pages upward (CmuxConversation).
    @ObservationIgnored let store: ConversationStore
    @ObservationIgnored let zoom = ChiefTextZoom()
    @ObservationIgnored let consent = ChiefAIConsent()
    /// Where the info page's header rests, kept across its pushes so the next one lays out at once.
    @ObservationIgnored var infoRestRowTop: CGFloat = -1

    private(set) var title: String
    private(set) var avatar = "C"
    private(set) var isMuted = false
    private(set) var sendsReadReceipts = true
    private(set) var isConnected = false
    /// The transcript takes a send now. Before Chief ever connected it has no sender and would
    /// drop the message after clearing the composer, so the screen holds the text instead.
    private(set) var acceptsSends = false
    private var newestID: String?
    private var failed: ChiefBarItem?
    /// The failed message whose Try Again was sent (its bar goes away).
    private var retriedFailureID: String?
    /// The streaming reply whose message already arrived: its bubble goes with the message,
    /// before the turn's end.
    private var answeredReply: String?

    init(_ conversation: any ChiefConversation) {
        self.conversation = conversation
        title = conversation.chief.name
        if let drawn = conversation.chief.avatar, !drawn.isEmpty { avatar = drawn }
        isMuted = conversation.chief.isMuted
        let backend = ChiefConversationBackend(conversation)
        self.backend = backend
        store = ConversationStore(backend: backend)
        store.addObserver { [weak self] _ in self?.refresh() }
        refresh()
    }

    isolated deinit {
        store.stop()
    }

    var conversationID: String? { backend.conversationID }

    // MARK: What the chrome shows

    var barItem: ChiefBarItem? {
        if isConnected, case let .failure(id, _)? = failed, id != retriedFailureID { return failed }
        if case let .macAway(reason) = conversation.availability { return .macAway(reason: reason) }
        return nil
    }

    /// The running turn as the screen draws it: without the reply text once its message arrived
    /// (the status line stays until the turn ends).
    var shownActivity: ChiefActivity? {
        guard var activity = conversation.activity else { return nil }
        if let reply = activity.replyID, answeredReply == Self.key(activity.id, reply) {
            activity.replyID = nil
            activity.reply = ""
        }
        return activity
    }

    var isWorking: Bool { conversation.activity != nil }

    var isUnavailable: Bool {
        if case .unavailable = conversation.availability { return true }
        return false
    }

    var canRetryConnecting: Bool {
        if case .unavailable(_, true, _) = conversation.availability { return true }
        return false
    }

    private static func key(_ turn: String, _ reply: String) -> String { "\(turn)\u{0}\(reply)" }

    private func refresh() {
        let newest = store.messages.last { $0.seq != nil && !$0.isScheduled }
        if newest?.id != newestID {
            // Chief's new message replaces the streaming bubble of the reply being written.
            if let newest, newest.senderID == ChiefMessageMapper.chiefID,
               let activity = conversation.activity, let reply = activity.replyID {
                answeredReply = Self.key(activity.id, reply)
            }
            newestID = newest?.id
        }
        // A failed turn is offered for Try Again only while it is the newest message.
        var next: ChiefBarItem?
        if let newest, newest.senderID == ChiefMessageMapper.chiefID, let failure = backend.failure(messageID: newest.id) {
            next = .failure(id: newest.id, failure)
        }
        if failed != next { failed = next }
        let connected = store.connection == .connected
        if isConnected != connected { isConnected = connected }
        let sends = store.meID != nil
        if acceptsSends != sends { acceptsSends = sends }
        guard let info = store.info else { return }
        if title != info.title { title = info.title }
        if let drawn = info.participant(ChiefMessageMapper.chiefID)?.initials, !drawn.isEmpty, drawn != avatar { avatar = drawn }
        if isMuted != info.listState.muted { isMuted = info.listState.muted }
        if sendsReadReceipts != info.listState.sendReadReceipts { sendsReadReceipts = info.listState.sendReadReceipts }
    }

    // MARK: What the chrome does

    /// Try Again on a failed turn: Chief does not run a failed turn again by itself, so this
    /// sends the message that the turn answered again, as a new message. Does nothing without a
    /// failed newest turn.
    func retryFailedTurn() {
        guard isConnected, case let .failure(id, _)? = failed, id != retriedFailureID,
              let failedMessage = store.message(id: id),
              let asked = store.messages.last(where: { message in
                  message.senderID == store.meID && !message.isUnsent && !message.isScheduled
                      && message.seq != nil && (message.seq ?? 0) < (failedMessage.seq ?? .max)
              }), let retry = ChiefRetryMessage(asked) else { return }
        // Before the send: the store tells its observers at once.
        retriedFailureID = id
        if !retry.send(to: store) { retriedFailureID = nil }
    }

    func retryConnecting() {
        conversation.retryConnecting()
    }

    /// My newest message's text, for Ask Cloud Chief with an empty composer.
    var newestOwnText: String {
        store.messages.last { $0.senderID == store.meID }?.text ?? ""
    }

    func setMuted(_ muted: Bool, rejected: @escaping @MainActor () -> Void) {
        store.updateListState(ConversationListStateChange(muted: muted)) { _ in rejected() }
    }

    func setSendsReadReceipts(_ on: Bool, rejected: @escaping @MainActor () -> Void) {
        store.updateListState(ConversationListStateChange(sendReadReceipts: on)) { _ in rejected() }
    }
}

/// A failed turn's input, built again without inventing text or dropping attachments: a message
/// whose attachment bytes are not on the phone is not offered for retry.
struct ChiefRetryMessage {
    let message: ConversationMessage
    private var images: [ConversationComposeImage] = []
    private var files: [ConversationPendingFile] = []

    init?(_ message: ConversationMessage) {
        self.message = message
        for attachment in message.attachments {
            guard let data = attachment.localData else { return nil }
            switch attachment.kind {
            case .image:
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let type = CGImageSourceGetType(source),
                      let mime = UTType(type as String)?.preferredMIMEType else { return nil }
                images.append(ConversationComposeImage(data: data, width: attachment.width, height: attachment.height, mimeType: mime))
            case .file:
                guard let info = attachment.file else { return nil }
                files.append(ConversationPendingFile(data: data, info: info))
            case .audio:
                return nil
            }
        }
        guard !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !message.attachments.isEmpty else { return nil }
    }

    @MainActor
    func send(to store: ConversationStore) -> Bool {
        store.send(
            text: message.text, images: images.map { ($0.data, $0.width, $0.height, $0.mimeType) },
            replyToID: message.replyToID, mentions: message.mentions, textRuns: message.textRuns,
            linkPreview: message.linkPreview, effect: message.effect, files: files
        ) != nil
    }
}

/// Chief's Zoom In, Zoom Out and Actual Size: a number of Dynamic Type sizes from the person's
/// own, so the transcript zooms the way the system text size does. Saved on this phone, one
/// setting for every Chief.
@MainActor
final class ChiefTextZoom {
    static let defaultsKey = "cmux.chief.textZoom.v1"

    /// Sizes from the person's own (0: Actual Size). Read from the defaults each time, so a
    /// zoom made on one Chief shows on the next one opened.
    var step: Int { defaults.integer(forKey: Self.defaultsKey) }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The size Chief draws at over the person's `system` size; nil (the system's own) at Actual Size.
    func textSize(system: ConversationTextSize) -> ConversationTextSize? {
        step == 0 ? nil : system.stepped(by: step)
    }

    /// The size shown now, as a share of Actual Size, in percent.
    func percent(system: ConversationTextSize) -> Int {
        system.stepped(by: step).percent(of: system)
    }

    func canZoomIn(system: ConversationTextSize) -> Bool {
        let shown = clamped(step, system: system)
        return system.stepped(by: shown) < system.stepped(by: shown + 1)
    }

    func canZoomOut(system: ConversationTextSize) -> Bool {
        let shown = clamped(step, system: system)
        return system.stepped(by: shown - 1) < system.stepped(by: shown)
    }

    func zoomIn(system: ConversationTextSize) {
        guard canZoomIn(system: system) else { return }
        save(step: clamped(step, system: system) + 1)
    }

    func zoomOut(system: ConversationTextSize) {
        guard canZoomOut(system: system) else { return }
        save(step: clamped(step, system: system) - 1)
    }

    func actualSize() {
        save(step: 0)
    }

    /// The step as drawn over `system`: one saved at another system size that reaches past the
    /// smallest or largest counts from where it stops, so one tap always moves the text.
    private func clamped(_ wanted: Int, system: ConversationTextSize) -> Int {
        let all = ConversationTextSize.allCases
        let base = all.firstIndex(of: system) ?? 0
        let target = all.firstIndex(of: system.stepped(by: wanted)) ?? base
        return target - base
    }

    private func save(step: Int) {
        guard step != self.step else { return }
        if step == 0 { defaults.removeObject(forKey: Self.defaultsKey) } else { defaults.set(step, forKey: Self.defaultsKey) }
    }
}
