import AppKit
import CmuxNextWakeups

/// AppKit's "on the active Space" for the page windows that are not on screen as windows, asked once.
///
/// Every in-tree page keeps a `CefNSWindow` of its own that is never ordered in (the page's view lives in the cmux
/// window), a hidden layer-hosted page's window has been taken off its parent window, and a page being created has
/// no parent yet. Chromium still reads each one's `isOnActiveSpace`: seven times for a page it shows, four for one it
/// hides, two or three for one it creates (`NativeWidgetNSWindowBridge::OnSpaceActivationMayHaveChanged`,
/// `OrderChildren`, `-orderFrontKeepWindowKeyState`). For a window that is not on screen AppKit answers whether
/// ordering it in would bring it onto the active Space (`NSWindow.h`), and asks the window server every time
/// (`NSCGSTransactionSynchronize`, `SLSWindowServerClientCopySpacesForWindows`, `SLSWindowIsOnCurrentSpace`). The
/// main thread waits for the window server in each read (2026-12-07: 10 main-thread stalls counted while 24 pages
/// opened, each one such read).
///
/// Only AppKit's yes is kept (``keepsYes``): the first such window that hears it keeps it for all of them. A no is
/// the answer of the window that asked and of no other, and that window asks again on its next read, so no page is
/// ever told it left the active Space on another window's answer (Chromium hides a page on a no). The yes is dropped
/// when one of the app's own windows comes on or leaves the screen (``occlusionChanged(of:)``: a Space change does
/// that to every window it shows or hides, and so do minimizing, hiding and covering one) and when the displays
/// change (``displaysChanged()``). A page window on screen (a child of the cmux window, a window of its own) never
/// reads it (``ChromiumPageWindowVisibility/followParentWindow(_:offScreen:)``).
///
/// One case drops nothing: a Space change that shows or hides none of the app's own windows (the person moves between
/// two Spaces and the app has a window on neither). The kept yes is still the answer there, by AppKit's definition
/// above: these windows are on no Space, and whether ordering one in would bring it onto the active Space does not
/// depend on which Space is the active one. That is read from the header, not measured. Were it ever wrong, the
/// cost is a yes read until one of the app's windows next changes, and a yes hides nothing.
///
/// It observes nothing itself: the runtime tells it, from the module's one observer of window occlusion
/// (``ChromiumWindowGuard``) and its one observer of the displays. Chromium hears of a Space change on its own, one
/// observer a page window, and those run before or after the app's windows change: one that runs first reads the
/// yes of the Space before. So after a drop the window that gave the yes is asked again once that run-loop pass has
/// committed its frame (``check()``), and when it now says no, every off-screen page window is told to read again
/// (AppKit's own occlusion notice, which Chromium answers by reading the window's Space). A yes again needs nothing:
/// whoever read early read the same.
@MainActor final class ChromiumOffScreenPageSpace {
    private let later: @MainActor (@escaping @MainActor () -> Void) -> Void
    private let windows: @MainActor () -> [NSWindow]
    private let reread: @MainActor (NSWindow) -> Void

    /// Whether AppKit's yes is kept: false until a page window hears one, and again after a change until one does.
    private(set) var keepsYes = false
    /// The page window that gave the kept yes. ``check()`` asks the same window, so a no is a change and not another
    /// window's own answer.
    private weak var asker: NSWindow?
    /// A kept yes was dropped and ``check()`` has not run yet.
    private var checking = false

    /// - Parameters:
    ///   - later: Runs its work once the current run-loop pass has committed its frame (``AfterFrameCommit``), when
    ///     the change has reached everything that hears of it in that pass and no frame waits on the ask.
    ///   - windows: The app's windows, for the page windows that read this answer.
    ///   - reread: Has Chromium read `window`'s Space again.
    nonisolated init(
        later: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { AfterFrameCommit().run($0) },
        windows: @escaping @MainActor () -> [NSWindow] = { (NSApp as NSApplication?)?.windows ?? [] },
        reread: @escaping @MainActor (NSWindow) -> Void = { ChromiumPageWindowVisibility.postOcclusionChange(of: $0) }
    ) {
        self.later = later
        self.windows = windows
        self.reread = reread
    }

    /// AppKit just gave `window` this `answer`. A yes is kept for every read from here on; a no is kept for nobody.
    func heard(_ answer: Bool, by window: NSWindow?) {
        guard answer else { return }
        keepsYes = true
        asker = window
    }

    /// `window`'s occlusion changed. One of the app's own windows (titled, no child of another, no page window) coming
    /// on or leaving the screen is how a Space change reaches the app, so it drops the kept yes. A panel without a
    /// title bar, a menu, a child window or a page window says nothing about the Space.
    func occlusionChanged(of window: NSWindow) {
        guard window.parent == nil, window.styleMask.contains(.titled), !ChromiumPageWindowVisibility.isPage(window) else { return }
        changed()
    }

    /// The displays changed (one added, removed or rearranged): the kept yes is dropped.
    func displaysChanged() {
        changed()
    }

    /// Drops the kept yes now and checks the next answer after this pass's frame. Nothing kept: nothing to drop.
    private func changed() {
        guard keepsYes else { return }
        keepsYes = false
        guard !checking else { return }
        checking = true
        later { [weak self] in self?.check() }
    }

    /// Asks again after a drop: one ask, of the window that gave the yes (the first off-screen page window when that
    /// one is gone or on screen now), and none when a page window heard a yes since. On a no, every off-screen page
    /// window is told to read again. No such window now: nothing to ask.
    private func check() {
        checking = false
        let pages = windows().filter { ChromiumPageWindowVisibility.isOffScreenPage($0) }
        guard let first = pages.first(where: { $0 === asker }) ?? pages.first, !first.isOnActiveSpace else { return }
        for page in pages { reread(page) }
    }
}
