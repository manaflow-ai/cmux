public import CmuxNextSettings

/// A viewer's change to one of its annotations (the markdown page's `cmux.markdown.annotate`) for the
/// chat that opened the file: the `annotations` event, which joins the chat's annotation draft
/// (webviews annotations/viewerAnnotationBridge.ts). Not an AgentPaneView extension: that type is at
/// its size limit.
public nonisolated struct AgentPaneViewerAnnotation: Sendable, Equatable {
    /// The change: `{op: "put" | "send", annotation}` or `{op: "remove", id}`.
    public let change: JSONValue

    public init(_ change: JSONValue) {
        self.change = change
    }

    /// Sends the change to `view`'s chat.
    @MainActor public func push(to view: AgentPaneView) {
        view.deliver([AgentPageEvent(kind: "annotations", value: change)],
                     scripts: ["window.cmuxAcpmuxBridge?.annotations?.(\(change.compactText));"])
    }
}
