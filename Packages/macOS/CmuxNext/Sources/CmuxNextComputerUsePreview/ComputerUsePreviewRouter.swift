public import AppKit
public import CmuxNextDaemon
public import CmuxNextTerminal
import os

private let logger = Logger(subsystem: "com.cmuxterm.next", category: "computer-use-preview")

/// Computer Use's live preview in the cmux surface its agent runs in: each `computer-use-preview`
/// event of the local daemon goes to that agent chat's card (via `showChat`) or that terminal pane's
/// (``TerminalComputerUsePreview``).
@MainActor
public final class ComputerUsePreviewRouter {
    public enum Size: String, Hashable, Sendable { case small, large, full }
    public struct Pointer: Hashable, Sendable {
        public var x: Double, y: Double, click: UInt64, windowWidth: Double?
        public init(x: Double, y: Double, click: UInt64, windowWidth: Double? = nil) { (self.x, self.y, self.click, self.windowWidth) = (x, y, click, windowWidth) }
    }
    public struct Place: Hashable, Sendable {
        public var x: Double, y: Double, size: Size
        public init(x: Double = 1, y: Double = 0, size: Size = .small) { (self.x, self.y, self.size) = (min(1, max(0, x)), min(1, max(0, y)), size) }
    }
    public struct Move: Hashable, Sendable {
        public var x: Double?, y: Double?, size: Size?
        public init(x: Double? = nil, y: Double? = nil, size: Size? = nil) { (self.x, self.y, self.size) = (x, y, size) }
    }
    public enum Action: Hashable, Sendable { case open, close, show, place(Move) }
    public struct ChatCard: Hashable, Sendable {
        public var session: String, app: String, done: Bool, frame: String?, pointer: Pointer?, place: Place?, hidden: Bool
        public init(session: String, app: String, done: Bool, frame: String? = nil, pointer: Pointer? = nil, place: Place? = nil, hidden: Bool = false) {
            (self.session, self.app, self.done, self.frame, self.pointer, self.place, self.hidden) = (session, app, done, frame, pointer, place, hidden)
        }
    }

    private let showChat: @MainActor (_ chat: String, _ card: ChatCard?, _ onAction: @escaping @MainActor (String, Action) -> Void) -> Bool
    private let place: @MainActor (_ session: String, _ update: [String: JSONValue]) -> Void
    private let controls: @MainActor () -> Bool
    private let terminal: @MainActor (_ terminal: String) -> (tab: String, host: TerminalHostView)?
    private var hidden: Set<String> = []
    private var terminalCards: [String: TerminalComputerUsePreview] = [:]
    private var subscription: UInt64?
    private var shownSession: [String: String] = [:]
    private var chatCards: [String: [String: JSONValue]] = [:]
    private var outcomes: [String: String] = [:]

    public init(showChat: @escaping @MainActor (_ chat: String, _ card: ChatCard?, _ onAction: @escaping @MainActor (String, Action) -> Void) -> Bool,
                terminal: @escaping @MainActor (String) -> (tab: String, host: TerminalHostView)?,
                place: @escaping @MainActor (_ session: String, _ update: [String: JSONValue]) -> Void = { _, _ in },
                controls: @escaping @MainActor () -> Bool = { true }) {
        self.showChat = showChat
        self.terminal = terminal
        self.place = place
        self.controls = controls
    }

    /// Follows `store`'s `computer-use-preview` events (pushed, never polled).
    public func follow(_ store: DaemonStore) {
        guard subscription == nil else { return }
        logger.notice("preview follows the local daemon's computer-use-preview events")
        subscription = store.sideEvents.subscribe { [weak self] event in
            guard case .unknown(name: "computer-use-preview", let payload) = event else { return }
            self?.take(payload)
        }
    }

    func take(_ payload: JSONValue) {
        guard case .object(let line) = payload, case .string(let session)? = line["session"],
              case .object(let surface)? = line["surface"] else { return }
        let card: [String: JSONValue]? = if case .object(let card)? = line["card"], card["hidden"] != nil || !hidden.contains(session) { card } else { nil }
        let state = card == nil ? "none" : (card?["done"] == .bool(true) ? "done" : "running")
        if case .string(let id)? = surface["chat"] {
            guard applies(session, running: state == "running", to: "chat:\(id)") else { return }
            if let card {
                if chatCards.count >= 32, chatCards[id] == nil { chatCards.removeAll() }
                chatCards[id] = card
            } else {
                chatCards[id] = nil
            }
            guard showInChat(card, for: id) else { return note(session, "\(state), no chat page yet") }
            note(session, "\(state) in its chat")
        } else if case .string(let id)? = surface["terminal"] {
            guard let (tab, host) = terminal(id) else { return note(session, "\(state), no terminal view") }
            guard applies(session, running: state == "running", to: "terminal:\(tab)") else { return }
            show(Self.terminalCard(card), tab: tab, host: host)
            note(session, "\(state) in terminal tab \(tab)")
        }
    }

    func applies(_ session: String, running: Bool, to key: String) -> Bool {
        let shown = shownSession[key]
        guard running || shown == nil || shown == session else { return false }
        if shownSession.count > 64 { shownSession.removeAll() }
        shownSession[key] = session
        return true
    }

    private func note(_ session: String, _ outcome: String) {
        guard outcomes[session] != outcome else { return }
        if outcomes.count > 64 { outcomes.removeAll() }
        outcomes[session] = outcome
        logger.notice("preview \(session, privacy: .public): \(outcome, privacy: .public)")
    }

    /// A chat's page was made or now shows another chat: replay any buffered cards.
    public func replayChats() {
        for (id, card) in chatCards { _ = showInChat(card, for: id) }
    }

    private func showInChat(_ card: [String: JSONValue]?, for id: String) -> Bool {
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
    static func update(_ move: Move) -> [String: JSONValue] {
        var update: [String: JSONValue] = [:]
        if let x = move.x { update["x"] = .number(x) }
        if let y = move.y { update["y"] = .number(y) }
        if let size = move.size { update["size"] = .string(size.rawValue) }
        return update
    }

    private func show(_ card: TerminalComputerUsePreview.Card?, tab: String, host: TerminalHostView) {
        let view: TerminalComputerUsePreview
        if let made = terminalCards[tab], host.computerUsePreview === made {
            view = made
        } else {
            guard card != nil else { return }
            view = TerminalComputerUsePreview()
            view.onClose = { [weak self] session in self?.hide(session) }
            view.onMove = { [weak self] session, move in
                self?.place(session, Self.update(.init(x: move.x, y: move.y, size: move.size.flatMap { .init(rawValue: $0.rawValue) })))
            }
            terminalCards[tab] = view
            host.computerUsePreview = view
        }
        view.movable = controls()
        view.show(card)
    }

    private func hide(_ session: String) {
        if hidden.count >= 64 { hidden.removeAll() }
        hidden.insert(session)
        place(session, ["hidden": .bool(true)])
    }

    private func unhide(_ session: String) {
        hidden.remove(session)
        place(session, ["hidden": .bool(false)])
    }

    static func chatCard(_ card: [String: JSONValue]?) -> ChatCard? {
        guard let card, case .string(let session)? = card["session"], case .string(let frame)? = card["frame"] else { return nil }
        let app: String = if case .string(let app)? = card["app"] { app } else { "" }
        var pointer: Pointer?
        if case .object(let p)? = card["pointer"], case .number(let x)? = p["x"], case .number(let y)? = p["y"] {
            let click: Double = if case .number(let c)? = p["click"] { c } else { 0 }
            let width: Double? = if case .number(let w)? = p["windowWidth"] { w } else { nil }
            pointer = .init(x: x, y: y, click: UInt64(max(0, click)), windowWidth: width)
        }
        return ChatCard(session: session, app: app, done: card["done"] == .bool(true), frame: frame, pointer: pointer,
                        place: Self.place(card), hidden: card["hidden"] == .bool(true))
    }

    static func place(_ card: [String: JSONValue]) -> Place? {
        guard case .object(let place)? = card["place"], case .number(let x)? = place["x"], case .number(let y)? = place["y"] else { return nil }
        let size: Size = if case .string(let raw)? = place["size"] { .init(rawValue: raw) ?? .small } else { .small }
        return .init(x: x, y: y, size: size)
    }

    static func terminalCard(_ card: [String: JSONValue]?) -> TerminalComputerUsePreview.Card? {
        guard let chat = chatCard(card) else { return nil }
        let place = chat.place.map { TerminalComputerUsePreview.Place(x: $0.x, y: $0.y, size: .init(rawValue: $0.size.rawValue) ?? .small) }
        return TerminalComputerUsePreview.Card(session: chat.session, app: chat.app, done: chat.done, frame: chat.frame ?? "",
                                               pointer: chat.pointer.map { CGPoint(x: $0.x, y: $0.y) }, clicks: Int(chat.pointer?.click ?? 0),
                                               place: place, hidden: chat.hidden)
    }
}
