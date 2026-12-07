import AppKit
import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings

/// A viewer's send dock (the markdown and diff pages; Lucas, 2026-12-06: "that floating menu thingy so that
/// we can use it to send to our chats/panes"): `<namespace>.sendTargets` answers the panes a Send can go to
/// (`{targets: [{id, kind, name}], default}`, ``PaneSendTargets``), and `<namespace>.sendAll {target?,
/// annotations}` sends the page's annotations there as one message. The page keeps its annotations until
/// then: they never sit in a chat's draft. No gesture check: the page runs no document script.
@MainActor
final class ViewerSendPageProvider: PageProvider {
    private weak var services: AppServices?
    private weak var relay: ViewerAnnotationRelay?
    private let key: String
    /// The page's op namespace: `cmux.markdown`, `cmux.diff`.
    private let namespace: String
    private let scope: @MainActor () -> ViewerAnnotationScope?
    private let owner: @MainActor () -> ViewerAnnotationOwner?
    /// The page's window, set once the page exists.
    var window: @MainActor () -> NSWindow? = { nil }
    /// The last list the page was given, by id: a send names one of them.
    private var offered: (byID: [String: PaneSendTarget], fallback: String) = ([:], PaneSendTargets.chief)

    init(services: AppServices, relay: ViewerAnnotationRelay, namespace: String, key: String,
         scope: @escaping @MainActor () -> ViewerAnnotationScope?, owner: @escaping @MainActor () -> ViewerAnnotationOwner?) {
        self.services = services
        self.relay = relay
        self.key = key
        self.namespace = namespace
        self.scope = scope
        self.owner = owner
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case namespace + ".sendTargets":
            let (targets, fallback) = offer()
            return ["targets": .array(targets.map { ["id": .string($0.id), "kind": .string($0.kind.rawValue), "name": .string($0.name)] }),
                    "default": .string(fallback)]
        case namespace + ".sendAll":
            guard let shown = scope(), let services, let relay else { throw PageError(code: "notAllowed", message: "The page shows nothing to send") }
            guard let annotations = params["annotations"]?.arrayValue, !annotations.isEmpty,
                  annotations.count <= ViewerAnnotationRelay.maximumReported,
                  params.compactText.utf8.count <= ViewerAnnotationRelay.maximumChangeBytes * 4 else {
                throw PageError.invalidParams("annotations are required")
            }
            _ = offer()
            let id = params["target"]?.stringValue ?? offered.fallback
            guard let target = offered.byID[id] else { throw PageError(code: namespace + ".no_target", message: "That pane is gone") }
            let ok: Bool
            switch target.kind {
            case .chat:
                guard let view = target.view else { throw PageError(code: namespace + ".no_target", message: "That chat is gone") }
                ok = relay.send(annotations, scope: shown, to: view, session: target.session)
            case .terminal, .chief:
                let ids = annotations.compactMap { ViewerAnnotationRelay.checkedId(of: ["op": "put", "annotation": $0], scope: shown) }
                guard ids.count == annotations.count else { throw PageError.invalidParams("an annotation is not this file's") }
                ok = await PaneSendTargets(services: services).deliverText(Self.plainText(annotations), to: target)
                if ok { relay.drop(ids, scope: shown) }
            }
            guard ok else { throw PageError(code: namespace + ".send_failed", message: "The pane did not take it") }
            return .object([:])
        default:
            throw PageError.unknownOp(op)
        }
    }

    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        throw PageError.unknownOp(stream)
    }

    /// The window's panes, with the pane focused last as the default (``PaneSendTargets/list(in:excluding:routed:)``);
    /// the chat the file's annotations go to (its opener, else the chat a person messaged last, else the
    /// workspace's chat) is listed too.
    private func offer() -> (targets: [PaneSendTarget], fallback: String) {
        guard let services else { return ([], PaneSendTargets.chief) }
        let routed = owner().flatMap { ChatQuoteDelivery.chat(for: $0, services: services) }
        let list = PaneSendTargets(services: services).list(in: window(), excluding: key, routed: routed)
        offered = (Dictionary(list.targets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), list.fallback)
        return list
    }

    /// The annotations as text for a terminal or Chief: per annotation its number, comment, quote and
    /// place (its own file's path and lines: a diff's annotations span files). Every field is one line
    /// with no control characters; a terminal gets the whole as one line (``PaneSendTargets/terminalLine(_:)``).
    static func plainText(_ annotations: [JSONValue]) -> String {
        var lines = ["Annotations:"]
        for (index, annotation) in annotations.enumerated() {
            let quote = PaneSendTargets.oneLine(annotation["text"]?.stringValue ?? "")
            let comment = PaneSendTargets.oneLine(annotation["annotation"]?.stringValue ?? "")
            let number = annotation["number"]?.intValue ?? index + 1
            lines.append("\(number). " + (comment.isEmpty ? "\u{201C}\(quote)\u{201D}" : comment))
            if !comment.isEmpty, !quote.isEmpty { lines.append("   \u{201C}\(quote)\u{201D}") }
            let place = annotation["where"]
            let path = PaneSendTargets.oneLine(place?["path"]?.stringValue ?? "")
            guard !path.isEmpty else { continue }
            if let start = place?["startLine"]?.intValue {
                let end = place?["endLine"]?.intValue ?? start
                lines.append("   " + path + ":" + (end > start ? "\(start)-\(end)" : "\(start)"))
            } else {
                lines.append("   " + path)
            }
        }
        return lines.joined(separator: "\n")
    }
}
