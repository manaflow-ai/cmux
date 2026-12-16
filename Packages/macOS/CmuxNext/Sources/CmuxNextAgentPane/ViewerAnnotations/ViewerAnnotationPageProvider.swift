import CmuxNextPages
import CmuxNextSettings
import Foundation

/// One viewer page's `<namespace>.annotate` op and `<namespace>.annotations` stream
/// (``ViewerAnnotationRelay/route(namespace:scope:owner:)``).
@MainActor
final class ViewerAnnotationPageProvider: PageProvider {
    private weak var relay: ViewerAnnotationRelay?
    private let namespace: String
    private let scope: @MainActor () -> ViewerAnnotationScope?
    private let owner: @MainActor () -> ViewerAnnotationOwner?

    init(relay: ViewerAnnotationRelay, namespace: String, scope: @escaping @MainActor () -> ViewerAnnotationScope?,
         owner: @escaping @MainActor () -> ViewerAnnotationOwner?) {
        self.relay = relay
        self.namespace = namespace
        self.scope = scope
        self.owner = owner
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == namespace + ".annotate", let relay else { throw PageError.unknownOp(op) }
        guard let shown = scope() else { throw PageError(code: "notAllowed", message: "The page shows nothing to annotate") }
        guard let change = params["change"], change.objectValue != nil,
              change.compactText.utf8.count <= ViewerAnnotationRelay.maximumChangeBytes else {
            throw PageError.invalidParams("change is required")
        }
        guard relay.annotate(change, scope: shown, owner: owner()) else {
            throw PageError(code: namespace + ".no_chat", message: "No agent chat can take this annotation")
        }
        return .object([:])
    }

    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        guard stream == namespace + ".annotations", let relay else { throw PageError.unknownOp(stream) }
        let stop = relay.listen(scope: scope, deliver: onEvent)
        return PageSubscription { stop() }
    }
}
