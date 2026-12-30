import AppKit
public import CmuxNextPageContract
public import CmuxNextDesign
import os

private let logger = Logger(subsystem: "com.cmuxterm.next", category: "computer-use-preview")

/// Computer Use's live preview in the cmux surface its agent runs in: each `computer-use-preview`
/// event of the local daemon (the worker's preview hub, cmux-computer-use preview.rs, relayed by
/// the daemon with the agent's surface) goes to that agent chat's card
/// (``AgentPaneComputerUsePreview``) or that terminal pane's (``TerminalComputerUsePreview``).
///
/// What a card shows, when it runs, turns done or goes, and whether previews run at all
/// (`computerUse.livePreview`) is the worker's. Where the person dragged a card, its size and
/// whether they hid it is the daemon's (computer_use_preview_place.rs): the router sends each
/// move, hide and show there (`remote-host-call computer_use.preview`), and every card comes back
/// with `place` and `hidden`. For a daemon that keeps none, the router still keeps the sessions the
/// person hid so a page that loads again does not bring their card back.
@MainActor
public final class ComputerUsePreviewRouter {
    /// Shows `card` on the agent chat view for acpmux session `chat`; returns false when no chat page exists yet.
    private let showChat: @MainActor (_ chat: String, _ card: ComputerUseChatPreview?, _ onAction: @escaping @MainActor (String, ComputerUseChatPreview.Action) -> Void) -> Bool
    /// Sends the person's change to a session's card to the daemon (`computer_use.preview
    /// {session, x?, y?, size?, hidden?}`).
    private let place: @MainActor (_ session: String, _ update: [String: JSONValue]) -> Void
    /// Whether a terminal pane's card can be dragged, made full size and hidden to a chip (on by
    /// default): off, it is the top right card a click enlarges.
    private let controls: @MainActor () -> Bool
    /// The terminal view of the tab whose terminal is `terminal` (`CMUX_TUI_TERMINAL_ID`), with the
    /// tab's id, if it has a surface.
    private let terminal: @MainActor (_ terminal: String) -> (tab: String, host: any ComputerUsePreviewTerminalHost)?
    private struct BoundedMap<Value> {
        private struct Entry {
            var value: Value
            var generation: UInt64
        }

        let maxEntries: Int
        private var storage: [String: Entry] = [:]
        private var inbox: [(key: String, generation: UInt64)] = []
        private var outbox: [(key: String, generation: UInt64)] = []
        private var nextGeneration: UInt64 = 0

        init(maxEntries: Int) {
            self.maxEntries = max(1, maxEntries)
        }

        var count: Int { storage.count }
        var queuedSlotCount: Int { inbox.count + outbox.count }

        subscript(key: String) -> Value? {
            get { storage[key]?.value }
            set {
                guard let newValue else {
                    storage.removeValue(forKey: key)
                    if storage.isEmpty {
                        inbox.removeAll(keepingCapacity: true)
                        outbox.removeAll(keepingCapacity: true)
                    } else {
                        compactIfNeeded()
                    }
                    return
                }
                if var existing = storage[key] {
                    existing.value = newValue
                    storage[key] = existing
                    return
                }
                while storage.count >= maxEntries {
                    guard let oldest = popOldest() else { break }
                    if storage[oldest.key]?.generation == oldest.generation {
                        storage.removeValue(forKey: oldest.key)
                    }
                }
                nextGeneration &+= 1
                storage[key] = Entry(value: newValue, generation: nextGeneration)
                inbox.append((key, nextGeneration))
                compactIfNeeded()
            }
        }

        func forEach(_ body: (String, Value) -> Void) {
            for (key, entry) in storage {
                body(key, entry.value)
            }
        }

        private mutating func popOldest() -> (key: String, generation: UInt64)? {
            if outbox.isEmpty {
                guard !inbox.isEmpty else { return nil }
                outbox = inbox.reversed()
                inbox.removeAll(keepingCapacity: true)
            }
            return outbox.popLast()
        }

        private mutating func compactIfNeeded() {
            guard inbox.count + outbox.count >= maxEntries * 2 else { return }
            var live: [(key: String, generation: UInt64)] = []
            live.reserveCapacity(storage.count)
            for item in outbox.reversed() where storage[item.key]?.generation == item.generation {
                live.append(item)
            }
            for item in inbox where storage[item.key]?.generation == item.generation {
                live.append(item)
            }
            inbox = live
            outbox.removeAll(keepingCapacity: true)
        }
    }

    /// Sessions whose card the person hid (a few per launch).
    private var hidden = BoundedMap<Void>(maxEntries: 64)
    private var subscription: UInt64?
    /// The session each surface's card shows (`chat:<id>`, `terminal:<tab>`): a surface shows one
    /// card, so a line of another session that ended (its card done or gone) leaves it alone.
    private var shownSession = BoundedMap<String>(maxEntries: 64)
    /// Each chat's newest card, for a chat whose page is made later (a chat started in the
    /// background, a tab not shown yet): ``replayChats()`` gives it then.
    private var chatCards = BoundedMap<[String: JSONValue]>(maxEntries: 32)
    /// What the last line of each session did, so the log says each change once.
    private var outcomes = BoundedMap<String>(maxEntries: 64)

    var chatCardCount: Int { chatCards.count }
    var chatCardQueuedSlotCount: Int { chatCards.queuedSlotCount }
    var shownSessionCount: Int { shownSession.count }

    public init(
        showChat: @escaping @MainActor (_ chat: String, _ card: ComputerUseChatPreview?, _ onAction: @escaping @MainActor (String, ComputerUseChatPreview.Action) -> Void) -> Bool,
        terminal: @escaping @MainActor (String) -> (tab: String, host: any ComputerUsePreviewTerminalHost)?,
        place: @escaping @MainActor (_ session: String, _ update: [String: JSONValue]) -> Void = { _, _ in },
        controls: @escaping @MainActor () -> Bool = { true }
    ) {
        self.showChat = showChat
        self.terminal = terminal
        self.place = place
        self.controls = controls
    }

    /// Follows `computer-use-preview` side events from the local daemon (pushed, never polled).
    public func follow(subscribe: (@escaping @MainActor (JSONValue) -> Void) -> UInt64) {
        guard subscription == nil else { return }
        logger.notice("preview follows the local daemon's computer-use-preview events")
        subscription = subscribe { [weak self] payload in
            self?.take(payload)
        }
    }

    func take(_ payload: JSONValue) {
        guard case .object(let line) = payload, case .string(let session)? = line["session"],
              case .object(let surface)? = line["surface"] else { return }
        // A daemon that keeps the place says `hidden` on every card (a hidden card shows as a chip);
        // for one that keeps none, a card the person hid shows none.
        let card: [String: JSONValue]? = if case .object(let card)? = line["card"], card["hidden"] != nil || hidden[session] == nil { card } else { nil }
        let state = card == nil ? "none" : (card?["done"] == .bool(true) ? "done" : "running")
        if case .string(let id)? = surface["chat"] {
            guard applies(session, running: state == "running", to: "chat:\(id)") else { return }
            chatCards[id] = card
            guard showInChat(card, chat: id) else { return note(session, "\(state), no chat page yet") }
            note(session, "\(state) in its chat")
        } else if case .string(let id)? = surface["terminal"] {
            guard let (tab, host) = terminal(id) else { return note(session, "\(state), no terminal view") }
            guard applies(session, running: state == "running", to: "terminal:\(tab)") else { return }
            show(Self.terminalCard(card), tab: tab, host: host)
            note(session, "\(state) in terminal tab \(tab)")
        }
    }

    /// Whether `session`'s line changes the card of surface `key`: a running card takes the surface
    /// (the agent acting now), any line of the session shown changes it, and a line of another
    /// session that is no longer running (done, gone) leaves the card shown alone.
    func applies(_ session: String, running: Bool, to key: String) -> Bool {
        let shown = shownSession[key]
        guard running || shown == nil || shown == session else { return false }
        shownSession[key] = session
        return true
    }

    private func note(_ session: String, _ outcome: String) {
        guard outcomes[session] != outcome else { return }
        outcomes[session] = outcome
        logger.notice("preview \(session, privacy: .public): \(outcome, privacy: .public)")
    }

    /// A chat's page was made or now shows another chat (``AgentTabStore/onTabSession``): the chats
    /// whose card came before their page (or while their page held an older card) get it now.
    public func replayChats() {
        chatCards.forEach { id, card in
            _ = showInChat(card, chat: id)
        }
    }

    private func showInChat(_ card: [String: JSONValue]?, chat id: String) -> Bool {
        showChat(id, Self.chatCard(card)) { [weak self] session, action in
            switch action {
            case .open: break
            case .close: self?.hide(session)
            case .show: self?.unhide(session)
            case .place(let move): self?.place(session, Self.update(move))
            }
        }
    }

    /// The daemon's update for a move from the page.
    static func update(_ move: ComputerUseChatPreview.Move) -> [String: JSONValue] {
        var update: [String: JSONValue] = [:]
        if let x = move.x { update["x"] = .number(x) }
        if let y = move.y { update["y"] = .number(y) }
        if let size = move.size { update["size"] = .string(size.rawValue) }
        return update
    }

    private func show(_ card: ComputerUseTerminalCard?, tab: String, host: any ComputerUsePreviewTerminalHost) {
        host.showComputerUsePreview(
            card,
            movable: controls(),
            onClose: { [weak self] session in self?.hide(session) },
            onMove: { [weak self] session, move in
                self?.place(session, Self.update(.init(x: move.x, y: move.y, size: move.size.flatMap { .init(rawValue: $0.rawValue) })))
            }
        )
    }

    private func hide(_ session: String) {
        hidden[session] = ()
        place(session, ["hidden": .bool(true)])
    }

    /// The person brought `session`'s card back: the daemon sends its newest frame at once.
    private func unhide(_ session: String) {
        hidden[session] = nil
        place(session, ["hidden": .bool(false)])
    }

    /// The agent chat's card of a preview line's `card`.
    static func chatCard(_ card: [String: JSONValue]?) -> ComputerUseChatPreview? {
        guard let card, case .string(let session)? = card["session"], case .string(let frame)? = card["frame"] else { return nil }
        let app: String = if case .string(let app)? = card["app"] { app } else { "" }
        var pointer: ComputerUseChatPreview.Pointer?
        if case .object(let p)? = card["pointer"], case .number(let x)? = p["x"], case .number(let y)? = p["y"] {
            let click: Double = if case .number(let c)? = p["click"] { c } else { 0 }
            let width: Double? = if case .number(let w)? = p["windowWidth"] { w } else { nil }
            pointer = .init(x: x, y: y, click: UInt64(max(0, click)), windowWidth: width)
        }
        return ComputerUseChatPreview(session: session, app: app, done: card["done"] == .bool(true), frame: frame, pointer: pointer,
                                           place: Self.place(card), hidden: card["hidden"] == .bool(true))
    }

    /// The card's `place {x, y, size}` as the daemon sends it; nil for none or a malformed one.
    static func place(_ card: [String: JSONValue]) -> ComputerUseChatPreview.Place? {
        guard case .object(let place)? = card["place"], case .number(let x)? = place["x"], case .number(let y)? = place["y"] else { return nil }
        let size: ComputerUseChatPreview.Size = if case .string(let raw)? = place["size"] { .init(rawValue: raw) ?? .small } else { .small }
        return .init(x: x, y: y, size: size)
    }

    /// The terminal pane's card of a preview line's `card`.
    static func terminalCard(_ card: [String: JSONValue]?) -> ComputerUseTerminalCard? {
        guard let chat = chatCard(card) else { return nil }
        let place = chat.place.map { ComputerUseTerminalCard.Place(x: $0.x, y: $0.y, size: .init(rawValue: $0.size.rawValue) ?? .small) }
        return ComputerUseTerminalCard(session: chat.session, app: chat.app, done: chat.done, frame: chat.frame ?? "",
                                       pointer: chat.pointer.map { CGPoint(x: $0.x, y: $0.y) }, clicks: Int(chat.pointer?.click ?? 0),
                                       place: place, hidden: chat.hidden)
    }
}
