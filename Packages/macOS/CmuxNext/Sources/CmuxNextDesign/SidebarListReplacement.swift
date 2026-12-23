public import AppKit

/// The person's own workspace list (`cmux.sidebar/1`): an extension, named in
/// `sidebar.workspaceListApp`, that draws the whole list in place of the built-in one. The app layer
/// mounts it on the app platform; the sidebar only hosts the view, so the script, its sandbox and its
/// data stay with the daemon's app host.
///
/// The built-in list is the default and the fallback (DESIGN R5): the sidebar draws it whenever
/// `content` is nil (no extension chosen, the app removed or hidden, apps cannot run here, safe
/// mode), not ready (loading), or has an `errorText` (a script error or a crash).
@MainActor
public protocol SidebarListReplacement: AnyObject {
    /// The chosen extension's list, mounted; nil while the built-in list is the one to draw.
    var content: (any SidebarCustomContent)? { get }
    /// Runs when `content` changed, or its readiness or error did.
    var onContentChange: (() -> Void)? { get set }
    /// Ends the mount and stops watching (the window's sidebar went away or was made again).
    func release()
}

/// A helper app's own sidebar: a native app in its own process (an any-content pane's helper, named in
/// `sidebar.workspaceListApp` as `helper:PATH`) that draws the sidebar's region from the Chief entry at
/// its top down to the last workspace row. The pane layer starts and watches the helper; the sidebar only
/// hosts the view.
///
/// cmux's own sidebar is the default and the fallback: it draws whenever `isDrawn` is false (no helper
/// chosen, one the person has not added, still starting, not responding, crashed or quit). Everything
/// outside the region (the titlebar row, the Priority view, the needs-you tray, the cards, the footer)
/// stays cmux's in every state.
@MainActor
public protocol SidebarRegionReplacement: AnyObject {
    /// The helper's view; nil while no helper is chosen. The sidebar keeps it in the region, hidden, from
    /// the helper's start: a helper learns its size from its view, and draws its first picture for it.
    var view: NSView? { get }
    /// Whether the helper draws the region now: it runs and has sent a picture.
    var isDrawn: Bool { get }
    /// Runs when `view` or `isDrawn` changed.
    var onChange: (() -> Void)? { get set }
    /// Ends the helper and stops watching (the window's sidebar went away or was made again).
    func release()
}
