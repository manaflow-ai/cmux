public import CmuxNextPages
public import CmuxNextSettings
import Foundation

/// What a viewer shows, as its annotations name it (`where`): one file (the markdown page), or one
/// repository's changes (the diff page).
public enum ViewerAnnotationScope: Hashable, Sendable {
    /// A file, by its ``ChatQuoteOpeners/key(_:)``.
    case file(String)
    /// A repository root's diff, by the same key of the root.
    case diff(String)
    /// A browser tab's design mode picks, by the tab's key.
    case browser(tab: String)

    public static func file(path: String) -> Self { .file(ChatQuoteOpeners.key(path)) }
    public static func diff(root: String) -> Self { .diff(ChatQuoteOpeners.key(root)) }

    /// The scope an annotation's `where` names; nil for a reply's annotation or a malformed one.
    init?(of annotation: JSONValue) {
        let place = annotation["where"]
        switch place?["kind"]?.stringValue {
        case "file":
            guard let path = place?["path"]?.stringValue, !path.isEmpty else { return nil }
            self = .file(path: path)
        case "diff":
            // The file must lie in the root: the chat opens it by its path.
            guard let root = place?["root"]?.stringValue, let path = place?["path"]?.stringValue,
                  !root.isEmpty, !path.split(separator: "/").contains(".."), path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return nil }
            self = .diff(root: root)
        case "browser":
            guard let tab = place?["tab"]?.stringValue, !tab.isEmpty else { return nil }
            self = .browser(tab: tab)
        default:
            return nil
        }
    }
}

/// The chat a viewer's new annotation goes to.
public enum ViewerAnnotationOwner: Sendable {
    /// The chat that opened this file (``ChatQuoteOpeners``), else the chat a person messaged last (in the
    /// workspace of the viewer's tab `viewer` first, then anywhere), else that workspace's agent chat. A file a
    /// chat opened with `cmux open` records no opener (Lucas, 2026-12-05: "none of these seem to be getting sent
    /// to my chat").
    case opener(path: String, viewer: String? = nil)
    /// The chat of this acpmux session (a diff tab's chat).
    case session(String)
}

/// Annotations made in a viewer belong to an agent chat's draft, one store for every surface
/// (webviews annotations/viewerAnnotationBridge.ts). A page's change (`<namespace>.annotate`) goes to
/// the chat that holds the annotation, or for a new one to the viewer's chat, as the `annotations`
/// event. Each chat page reports its session's viewer annotations after each change
/// (`annotations.changed`, ``chatReported(view:value:)``), and every open viewer of each scope gets
/// that scope's list on its `<namespace>.annotations` stream, so its markers are the chats'.
@MainActor
public final class ViewerAnnotationRelay {
    /// The most annotations one chat report may carry.
    public static let maximumReported = 200
    /// The longest id, and the longest quoted text or comment, a change may carry.
    public static let maximumId = 128
    public static let maximumText = 16 * 1024
    /// The largest change a page may send (the chat checks each field again): room for a quote and a
    /// comment both at `maximumText` characters, each up to 6 bytes as escaped JSON (`\uXXXX`), plus
    /// 8 KiB for the id and the keys. Six bytes covers any one-scalar character, so only near-limit text of
    /// multi-scalar characters (joined emoji, many combining marks) can pass the field checks and still reach it.
    public static let maximumChangeBytes = 2 * maximumText * 6 + 8 * 1024

    /// The live chat page for a new annotation's owner, and the session to name to it (a hidden chat
    /// page shows no session of its own).
    private let chat: @MainActor (ViewerAnnotationOwner) -> (view: AgentPaneView, session: String?)?
    /// Sends a viewer annotation that no live chat holds or owns (the file was not opened by an agent
    /// chat, or that chat closed): the host gives it to Chief as a quote with its comment. False when
    /// it cannot.
    private let fallback: @MainActor (JSONValue) -> Bool
    /// Each chat session's last reported viewer annotations, and the chat page that reported them.
    private var chats: [String: Chat] = [:]
    /// The open viewers' streams: what each shows now, and where its list goes.
    private var viewers: [UUID: Viewer] = [:]

    private struct Chat {
        weak var view: AgentPaneView?
        var list: [JSONValue]
    }

    private struct Viewer {
        let scope: @MainActor () -> ViewerAnnotationScope?
        let deliver: @MainActor (JSONValue) -> Void
    }

    public init(chat: @escaping @MainActor (ViewerAnnotationOwner) -> (view: AgentPaneView, session: String?)?,
                fallback: @escaping @MainActor (JSONValue) -> Bool = { _ in false }) {
        self.chat = chat
        self.fallback = fallback
    }

    /// The page route that serves a viewer's annotations: `<namespace>.annotate {change}` and the
    /// stream `<namespace>.annotations`, for what `scope` names now and with `owner`'s chat for a new one.
    public func route(namespace: String, scope: @escaping @MainActor () -> ViewerAnnotationScope?,
                      owner: @escaping @MainActor () -> ViewerAnnotationOwner?) -> PageRoute {
        PageRoute(prefix: namespace + ".annotat", provider: ViewerAnnotationPageProvider(
            relay: self, namespace: namespace, scope: scope, owner: owner))
    }

    /// Hands a viewer's change (`{op, annotation | id}`) in `scope` to its chat; false when the change
    /// is not valid there or no live chat can take it.
    public func annotate(_ change: JSONValue, scope: ViewerAnnotationScope, owner: ViewerAnnotationOwner?) -> Bool {
        guard let id = Self.checkedId(of: change, scope: scope) else { return false }
        let op = change["op"]?.stringValue
        // An annotation a chat holds goes to that chat's session.
        if let session = chats.first(where: { $0.value.list.contains { $0["id"]?.stringValue == id } })?.key {
            if let view = chats[session]?.view, view.model.hasHandshake {
                push(change, session: session, to: view)
                return true
            }
            // Its chat is closed: a remove takes it off the viewers now (the chat's draft keeps it,
            // and shows it again when the chat opens).
            guard op == "remove" else { return false }
            chats[session]?.list.removeAll { $0["id"]?.stringValue == id }
            publish(scope)
            return true
        }
        // A new one goes to the viewer's chat. With no live chat to hold it, the viewer keeps it as its
        // own until it is sent (Lucas, 2026-12-04: "Add to chat" always opens the comment, as in the
        // chat), and the send goes to Chief as a quote with its comment.
        guard let owner, let target = chat(owner) else {
            guard op == "send", let annotation = change["annotation"] else { return true }
            return fallback(annotation)
        }
        push(change, session: target.session, to: target.view)
        return true
    }

    /// Sends a viewer's `annotations` (each valid in `scope`) as one message from chat page `view`
    /// (session `session`): one another chat holds leaves that chat first, then every one but the last
    /// goes into this chat's draft and the last one's send takes them all (a viewer's send dock).
    public func send(_ annotations: [JSONValue], scope: ViewerAnnotationScope, to view: AgentPaneView, session: String?) -> Bool {
        let ids = annotations.map { Self.checkedId(of: ["op": "put", "annotation": $0], scope: scope) }
        guard let last = annotations.last, view.model.hasHandshake, !ids.contains(nil) else { return false }
        for case let id? in ids {
            for (held, chat) in chats where held != session && chat.list.contains(where: { $0["id"]?.stringValue == id }) {
                if let other = chat.view, other.model.hasHandshake { push(["op": "remove", "id": .string(id)], session: held, to: other) }
            }
        }
        for annotation in annotations.dropLast() { push(["op": "put", "annotation": annotation], session: session, to: view) }
        push(["op": "send", "annotation": last, "with": .array(ids.dropLast().compactMap { $0.map(JSONValue.string) })],
             session: session, to: view)
        return true
    }

    /// Takes annotations `ids` in `scope` off every chat that holds them (a viewer sent them elsewhere).
    public func drop(_ ids: [String], scope: ViewerAnnotationScope) {
        for id in ids { _ = annotate(["op": "remove", "id": .string(id)], scope: scope, owner: nil) }
    }

    private func push(_ change: JSONValue, session: String?, to view: AgentPaneView) {
        var routed = change.objectValue ?? [:]
        if let session { routed["sessionId"] = .string(session) }
        AgentPaneViewerAnnotation(.object(routed)).push(to: view)
    }

    /// Chat page `view`'s viewer annotations for its session (`annotations.changed {sessionId,
    /// annotations}`): each scope whose list changed goes to its viewers.
    public func chatReported(view: AgentPaneView, value: JSONValue) {
        guard let session = value["sessionId"]?.stringValue, !session.isEmpty else { return }
        report(session: session, list: value["annotations"]?.arrayValue ?? [], view: view)
    }

    /// Session `session`'s viewer annotations now, as its chat page `view` reported them.
    func report(session: String, list reported: [JSONValue], view: AgentPaneView? = nil) {
        let list = Array(reported.prefix(Self.maximumReported))
        let touched = Set(Self.scopes(chats[session]?.list ?? []) + Self.scopes(list))
        chats[session] = list.isEmpty ? nil : Chat(view: view, list: list)
        for scope in touched { publish(scope) }
    }

    /// A viewer that gets its scope's list (`{annotations}`) now and after each change, until the
    /// returned stop runs.
    public func listen(scope: @escaping @MainActor () -> ViewerAnnotationScope?, deliver: @escaping @MainActor (JSONValue) -> Void) -> () -> Void {
        let id = UUID()
        viewers[id] = Viewer(scope: scope, deliver: deliver)
        if let shown = scope() { deliver(value(for: shown)) }
        return { [weak self] in self?.viewers[id] = nil }
    }

    /// The `{annotations}` value for `scope`: every chat's annotations made in it.
    func value(for scope: ViewerAnnotationScope) -> JSONValue {
        ["annotations": .array(chats.values.flatMap { $0.list.filter { ViewerAnnotationScope(of: $0) == scope } })]
    }

    private func publish(_ scope: ViewerAnnotationScope) {
        let value = value(for: scope)
        for viewer in viewers.values where viewer.scope() == scope { viewer.deliver(value) }
    }

    /// The id the change is about, when it is a valid change in `scope`: a known op, a bounded id,
    /// and for a put or send an annotation of that scope with bounded text.
    public static func checkedId(of change: JSONValue, scope: ViewerAnnotationScope) -> String? {
        let bounded = { (text: String?) in text.map { !$0.isEmpty && $0.count <= maximumId } ?? false }
        switch change["op"]?.stringValue {
        case "remove":
            let id = change["id"]?.stringValue
            return bounded(id) ? id : nil
        case "put", "send":
            guard let annotation = change["annotation"], let id = annotation["id"]?.stringValue, bounded(id),
                  let text = annotation["text"]?.stringValue, !text.isEmpty, text.count <= maximumText,
                  (annotation["annotation"]?.stringValue?.count ?? 0) <= maximumText,
                  ViewerAnnotationScope(of: annotation) == scope else { return nil }
            return id
        default:
            return nil
        }
    }

    private static func scopes(_ list: [JSONValue]) -> [ViewerAnnotationScope] { list.compactMap(ViewerAnnotationScope.init(of:)) }
}
