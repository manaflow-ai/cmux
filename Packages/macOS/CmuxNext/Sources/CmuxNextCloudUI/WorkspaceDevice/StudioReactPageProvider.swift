import CmuxNextPages
import CmuxNextSettings
import Foundation

/// The narrow bridge used by the React Cloud Studio surface. The device remains the owner of
/// drafts, transport and transcript history. This provider only translates page intents and fans
/// out immutable view snapshots to subscribers.
@MainActor
final class StudioReactPageProvider: PageProvider {
    typealias Snapshot = () -> JSONValue

    private let snapshot: Snapshot
    private let onDraft: @MainActor (String) -> Void
    private let onSubmit: @MainActor () -> Void
    private let onCancel: @MainActor () -> Void
    private let onRetry: @MainActor () -> Void
    private let onAnswer: @MainActor (String, String) -> Void
    private let onAgent: @MainActor (String) -> Void
    private let onModel: @MainActor () -> Void
    private let onTerminal: @MainActor () -> Void
    private let onBrowser: @MainActor () -> Void
    private let onOptions: @MainActor () -> Void
    private var listeners = [UUID: @MainActor (JSONValue) -> Void]()

    init(snapshot: @escaping Snapshot,
         onDraft: @escaping @MainActor (String) -> Void,
         onSubmit: @escaping @MainActor () -> Void,
         onCancel: @escaping @MainActor () -> Void,
         onRetry: @escaping @MainActor () -> Void,
         onAnswer: @escaping @MainActor (String, String) -> Void,
         onAgent: @escaping @MainActor (String) -> Void,
         onModel: @escaping @MainActor () -> Void,
         onTerminal: @escaping @MainActor () -> Void,
         onBrowser: @escaping @MainActor () -> Void,
         onOptions: @escaping @MainActor () -> Void) {
        self.snapshot = snapshot
        self.onDraft = onDraft
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self.onRetry = onRetry
        self.onAnswer = onAnswer
        self.onAgent = onAgent
        self.onModel = onModel
        self.onTerminal = onTerminal
        self.onBrowser = onBrowser
        self.onOptions = onOptions
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard context.page == PageDescriptor.cloudStudio.id else { throw PageError.unknownOp(op) }
        switch op {
        case "cmux.cloudStudio.draft":
            guard let text = params["text"]?.stringValue, text.utf8.count <= 1_048_576 else {
                throw PageError.invalidParams("text")
            }
            onDraft(text)
            return .null
        case "cmux.cloudStudio.submit": onSubmit()
        case "cmux.cloudStudio.cancel": onCancel()
        case "cmux.cloudStudio.retry": onRetry()
        case "cmux.cloudStudio.answer":
            guard let id = params["id"]?.stringValue, !id.isEmpty,
                  let text = params["text"]?.stringValue, !text.isEmpty,
                  text.utf8.count <= 32_768 else { throw PageError.invalidParams("answer") }
            onAnswer(id, text)
        case "cmux.cloudStudio.agent":
            guard let agent = params["agent"]?.stringValue else { throw PageError.invalidParams("agent") }
            onAgent(agent)
        case "cmux.cloudStudio.model": onModel()
        case "cmux.cloudStudio.openTerminal": onTerminal()
        case "cmux.cloudStudio.openBrowser": onBrowser()
        case "cmux.cloudStudio.options": onOptions()
        default: throw PageError.unknownOp(op)
        }
        return .null
    }

    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        guard context.page == PageDescriptor.cloudStudio.id, stream == "cmux.cloudStudio.state" else {
            throw PageError.unknownOp(stream)
        }
        let id = UUID()
        listeners[id] = onEvent
        onEvent(snapshot())
        return PageSubscription { [weak self] in
            self?.listeners[id] = nil
        }
    }

    func publish() {
        let value = snapshot()
        for listener in listeners.values { listener(value) }
    }
}
