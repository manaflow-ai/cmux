/// Content a switch away from takes off screen in its own transaction, never kept by a hold until the next tab
/// paints: a live device screen (a phone tab's simulator), which on a kept frame looks like it is still the tab
/// shown and stays on screen over the next tab's chrome (2026-12-11 feedback: Cmd-T on a phone tab left the
/// simulator over the New Tab page for a frame or more).
@MainActor
public protocol PaneContentLeavesAtOnce: AnyObject {
    var leavesAtOnce: Bool { get }
}
