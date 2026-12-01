/// A page in a workspace that draws its own frames (a chat's web page, a terminal). Parked with its workspace,
/// it draws nothing, and shown again it shows the last frame it drew, at the size it drew it, until
/// it lays out again.
@MainActor
public protocol WorkspacePageRedrawing: AnyObject {
    /// It drew before. One that has not covers itself with its own loading state.
    var hasDrawnFrame: Bool { get }
    /// Runs `body` once it drew at the size it shows at after the next layout.
    func whenRedrawn(_ body: @escaping () -> Void)
    /// The layout that gives it the size it shows at is done (`WorkspaceFirstFrame.whenReady`): a page that
    /// learns of its new size only from that layout (a terminal) answers now when it has nothing more to draw.
    func revealLayoutDone()
}

extension WorkspacePageRedrawing {
    public func revealLayoutDone() {}
}
