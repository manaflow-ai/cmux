import CmuxNextPages
import CmuxNextSettings
import Foundation

/// What the React Cloud chat asks of its chat, checked for shape. ``StudioChatPage`` decides
/// whether the chat takes it now.
nonisolated enum StudioPageIntent: Equatable {
    case draft(String), submit(String), cancel, retry, answer(id: String, text: String)
    case agent(StudioAgent), configure(effort: String?, mode: String?), model
    case reconnect, history, openURL(URL), openTerminal, openBrowser, options

    init(op: String, params: JSONValue) throws {
        func text(_ key: String, limit: Int) throws -> String {
            guard let value = params[key]?.stringValue, value.utf8.count <= limit else { throw PageError.invalidParams(key) }
            return value
        }
        switch op {
        case "cmux.cloudStudio.draft": self = .draft(try text("text", limit: 1 << 20))
        case "cmux.cloudStudio.submit": self = .submit(try text("text", limit: 1 << 20))
        case "cmux.cloudStudio.cancel": self = .cancel
        case "cmux.cloudStudio.retry": self = .retry
        case "cmux.cloudStudio.answer":
            let id = try text("id", limit: 256), answer = try text("text", limit: 32 << 10)
            guard !id.isEmpty, !answer.isEmpty else { throw PageError.invalidParams("answer") }
            self = .answer(id: id, text: answer)
        case "cmux.cloudStudio.agent":
            guard let agent = StudioAgent(rawValue: try text("agent", limit: 32)) else { throw PageError.invalidParams("agent") }
            self = .agent(agent)
        case "cmux.cloudStudio.configure":
            let effort = params["effort"]?.stringValue, mode = params["mode"]?.stringValue
            guard effort.map({ $0.isEmpty || StudioAgent.codex.efforts.contains($0) }) ?? true else { throw PageError.invalidParams("effort") }
            guard mode.map({ $0.isEmpty || StudioAgent.codex.modes.contains($0) }) ?? true else { throw PageError.invalidParams("mode") }
            self = .configure(effort: effort, mode: mode)
        case "cmux.cloudStudio.model": self = .model
        case "cmux.cloudStudio.reconnect": self = .reconnect
        case "cmux.cloudStudio.history": self = .history
        case "cmux.cloudStudio.openUrl":
            guard let url = URL(string: try text("url", limit: 8 << 10)),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw PageError.invalidParams("url") }
            self = .openURL(url)
        case "cmux.cloudStudio.openTerminal": self = .openTerminal
        case "cmux.cloudStudio.openBrowser": self = .openBrowser
        case "cmux.cloudStudio.options": self = .options
        default: throw PageError.unknownOp(op)
        }
    }
}

/// The narrow bridge used by the React Cloud Studio surface. The device remains the owner of
/// drafts, transport and transcript history. This provider only translates page intents and fans
/// out immutable view snapshots to subscribers.
@MainActor
final class StudioReactPageProvider: PageProvider {
    /// The chat's state; with `true`, its whole log, else only the rows since the last publish.
    typealias Snapshot = @MainActor (_ whole: Bool) -> JSONValue

    private let snapshot: Snapshot
    private let perform: @MainActor (StudioPageIntent) -> Void
    private var listeners = [UUID: @MainActor (JSONValue) -> Void]()

    init(snapshot: @escaping Snapshot, perform: @escaping @MainActor (StudioPageIntent) -> Void) {
        self.snapshot = snapshot
        self.perform = perform
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard context.page == PageDescriptor.cloudStudio.id else { throw PageError.unknownOp(op) }
        perform(try StudioPageIntent(op: op, params: params))
        return .null
    }

    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        guard context.page == PageDescriptor.cloudStudio.id, stream == "cmux.cloudStudio.state" else {
            throw PageError.unknownOp(stream)
        }
        let id = UUID()
        listeners[id] = onEvent
        onEvent(snapshot(true))
        return PageSubscription { [weak self] in
            self?.listeners[id] = nil
        }
    }

    func publish() {
        guard !listeners.isEmpty else { return }
        let value = snapshot(false)
        for listener in listeners.values { listener(value) }
    }
}
