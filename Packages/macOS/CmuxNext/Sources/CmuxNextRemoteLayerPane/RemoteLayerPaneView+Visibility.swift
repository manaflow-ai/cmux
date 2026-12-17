public import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import CmuxRemoteLayerWire

/// Tells a pane's helper whether the person can see the pane and whether cmux shows something of its own over it
/// (``RemoteLayerMessage/Visibility``), so what the helper shows in windows of its own over the pane (a popover, an
/// alert, a sheet) leaves the screen with the pane's tab and never lies over a card or sheet of cmux's: the approval
/// card, a consent sheet.
///
/// Not shown: the view is in no window, or hidden (its tab is not the selected one). Covered: cmux's window has a
/// sheet, a dialog of cmux's blocks the whole window, or one of cmux's dialog cards (the approval card, a consent that
/// floats over every app) lies over the pane. Not every child window of cmux's covers: its overlay host is one, the
/// size of the window, for as long as the window shows. A window that is minimized, on another Space or behind
/// another app is not the key one, which ``RemoteLayerMessage/Activation`` already says.
///
/// Read when the view says something changed (hidden, shown, moved to a window), before each input, when the approval
/// card shows or goes, and, only while the helper has such a window up (``RemoteLayerMessage/Presenting``), at each
/// display refresh, with the pane's place on screen: a window moves, and a sheet of cmux's opens, with no word to the
/// view. A pane whose helper shows nothing of its own is never read on a refresh.
@MainActor
final class RemoteLayerPaneVisibility {
    private weak var view: RemoteLayerPaneView?
    /// What the helper was told last. A helper that was told nothing takes the pane as shown and not covered.
    private var last = RemoteLayerMessage.Visibility(shown: true)
    /// The helper has a window of its own over the pane.
    private(set) var presenting = false
    /// Where cmux's dialog cards are on screen now (tests replace it).
    var cards: @MainActor () -> [NSRect] = {
        NSApplication.shared.windows.filter { $0 is CmuxFloatingDialogPanel && $0.isVisible }.map(\.frame)
    }
    /// Display refreshes read so far (tests, `remoteLayer.state`).
    private(set) var refreshes = 0
    private lazy var frames = FrameClient(owner: "remoteLayer.follow", isAnimation: false, scheduler: { [weak self] in
        self?.view.map(FrameScheduler.forView) ?? .app
    }) { [weak self] _ in self?.refreshed() ?? false }

    init(view: RemoteLayerPaneView) {
        self.view = view
    }

    /// The pane's state now.
    static func state(inWindow: Bool, hidden: Bool, pane: NSRect, blocked: Bool, cards: [NSRect]) -> RemoteLayerMessage.Visibility {
        guard inWindow, !hidden else { return .init(shown: false) }
        return .init(shown: true, covered: blocked || cards.contains { $0.intersects(pane) })
    }

    /// A new helper connected (`hello`): it takes the pane as shown and not covered until told otherwise, and has
    /// nothing up.
    func helloSent() {
        last = .init(shown: true)
        setPresenting(false)
    }

    /// The helper put a window of its own over the pane, or took its last one away.
    func setPresenting(_ presenting: Bool) {
        self.presenting = presenting
        if presenting {
            // Where the pane is now: its window may have moved since the last input.
            view?.reportGeometry()
            frames.activate()
        } else {
            frames.deactivate()
        }
    }

    /// A display refresh while the helper has a window up: where the pane is, and whether it is shown and covered.
    /// True keeps the refreshes coming.
    func refreshed() -> Bool {
        guard presenting, let view, view.contextID != 0 else { return false }
        refreshes += 1
        view.reportGeometry()
        return true
    }

    /// Sends the pane's state when it differs from what the helper was told.
    func report() {
        guard let view else { return }
        var state = RemoteLayerMessage.Visibility(shown: false)
        if let window = view.window {
            let pane = window.convertToScreen(view.convert(view.bounds, to: nil))
            let blocked = window.attachedSheet != nil || WindowOverlayHost.existingHost(for: window)?.blocksWholeWindow == true
            state = Self.state(inWindow: true, hidden: view.isHiddenOrHasHiddenAncestor, pane: pane, blocked: blocked, cards: cards())
        }
        guard state != last else { return }
        // Before `hello` nothing is sent: `hello` starts from shown again, and the pane is read after it.
        last = state
        view.session?.sendState(.visibility(state))
    }
}

extension RemoteLayerPaneView {
    public override func viewDidHide() {
        super.viewDidHide()
        visibility.report()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        visibility.report()
    }
}
