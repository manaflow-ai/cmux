import AppKit
import CmuxNextWakeups
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// The pane's acpmux v2 chat-rows client host, wired by the app to ``AcpmuxChatRowsHost``.
public protocol AgentPaneChatRowsHosting: Sendable {
    nonisolated func open(sid: String, request: Data) async throws -> String
    nonisolated func close(sid: String) async throws
    nonisolated func page(sid: String, request: Data) async throws
    nonisolated func blob(sid: String, id: String, request: Data) async throws -> String
    nonisolated func taken(batch number: Int)
    nonisolated func setHidden(_ hidden: Bool)
    nonisolated func pageGone()
}

/// The agent page's `cmux.agent.chat.rows.*` operations (the design doc's host contract), on a page
/// route of their own so ``AgentPageProvider`` never sees them.
@MainActor
public final class AgentPaneChatRows: PageProvider {
    public struct HostFactory {
        public let receiveBody: String
        public let make: @MainActor (String, @escaping @Sendable (String) -> Void) -> any AgentPaneChatRowsHosting
        public init(receiveBody: String, make: @escaping @MainActor (String, @escaping @Sendable (String) -> Void) -> any AgentPaneChatRowsHosting) { (self.receiveBody, self.make) = (receiveBody, make) }
    }

    static let prefix = AgentPageOps.namespace + "chat.rows."
    private let receiveBody: String

    var socket: @MainActor () -> String?
    var isRemote: @MainActor () -> Bool
    var holdsSession: @MainActor (String) -> Bool
    var isHidden: @MainActor () -> Bool = { true }
    var makeHost: @MainActor (String, @escaping @Sendable (String) -> Void) -> (any AgentPaneChatRowsHosting)?
    var evaluate: @MainActor (String) -> Void = { _ in }

    private(set) var host: (any AgentPaneChatRowsHosting)?
    private var probe: AgentPaneVisibilityProbe?
    private var hiddenSent: Bool?

    init(model: AgentPaneModel?, factory: HostFactory? = nil) {
        receiveBody = factory?.receiveBody ?? "window.cmuxChatRows.receive(JSON.parse(batch));"
        makeHost = { path, deliver in factory?.make(path, deliver) }
        socket = { [weak model] in model?.pendingAsksSocket }
        isRemote = { [weak model] in model.map { $0.remoteChat || $0.transport.remoteWire } ?? true }
        holdsSession = { [weak model] session in model?.transport.sessions.contains(session) ?? false }
    }

    func watch(_ page: PageWebView) {
        let body = receiveBody
        isHidden = { [weak page] in page.map(AgentPaneFramePacer.nobodySees) ?? true }
        evaluate = { [weak page] batch in page?.evaluate(body, argument: "batch", text: batch) }
        let probe = AgentPaneVisibilityProbe(frame: .zero)
        probe.onChange = { [weak self] in self?.refreshHidden() }
        self.probe = probe
        page.addSubview(probe)
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op.hasPrefix(Self.prefix), let body = params.foundationObject as? [String: Any] else { throw PageError.invalidParams(op) }
        let name = String(op.dropFirst(Self.prefix.count))
        if name == "taken" {
            guard let batch = (body["batch"] as? NSNumber)?.intValue else { throw PageError.invalidParams(op) }
            refreshHidden(); host?.taken(batch: batch); return .null
        }
        guard let sid = body["sid"] as? String, let request = try? JSONSerialization.data(withJSONObject: body) else {
            throw PageError.invalidParams(op)
        }
        switch name {
        case "open":
            guard let chat = body["chat"] as? String else { throw PageError.invalidParams(op) }
            guard holdsSession(chat) else {
                throw PageError(code: AgentPaneTransportError.sessionNotInPane.rawValue, message: "This chat is not one of the pane's")
            }
            return .object(["sid": .string(try await openHost().open(sid: sid, request: request))])
        case "close":
            guard let host else { throw Self.refusal("chat.rows.name") }
            try await host.close(sid: sid); return .null
        case "page":
            guard let host else { throw Self.refusal("chat.rows.name") }
            try await host.page(sid: sid, request: request); return .null
        case "blob":
            guard let id = body["id"] as? String else { throw PageError.invalidParams(op) }
            guard let host else { throw Self.refusal("chat.rows.name") }
            return .object(["id": .string(try await host.blob(sid: sid, id: id, request: request))])
        default:
            throw PageError.unknownOp(op)
        }
    }

    public func pageDidClose() { host?.pageGone(); host = nil; hiddenSent = nil }

    private func openHost() throws -> any AgentPaneChatRowsHosting {
        if let host { return host }
        guard !isRemote() else { throw Self.refusal("chat.rows.off") }
        guard let path = socket(), !path.isEmpty else {
            throw PageError(code: AgentPaneTransportError.noConnection.rawValue, message: "The pane has no connection yet")
        }
        guard let host = makeHost(path, { [weak self] batch in MainDelivery().run { self?.evaluate(batch) } }) else {
            throw Self.refusal("chat.rows.off")
        }
        self.host = host; refreshHidden(); return host
    }

    private func refreshHidden() {
        guard let host else { return }
        let hidden = isHidden()
        guard hiddenSent != hidden else { return }
        hiddenSent = hidden; host.setHidden(hidden)
    }

    public nonisolated static func refusal(_ code: String) -> PageError {
        PageError(code: code, message: "The chat's rows are not available")
    }
}
