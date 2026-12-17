public import AppKit
import CmuxNextDesign
import CmuxRemoteLayerWire

/// Tells a pane's helper whether the person can see the pane and whether cmux shows something of its own over it
/// (``RemoteLayerMessage/Visibility``), so what the helper shows in windows of its own over the pane (a tooltip, a
/// popover, an alert, a sheet) leaves the screen with the pane's tab and never lies over a card or sheet of cmux's:
/// the approval card, a consent sheet. It also tells the helper where the pane is when cmux's window moves, which no
/// view callback says, so those windows follow the pane.
///
/// Not shown: the view is in no window, or hidden (its tab is not the selected one). Covered: cmux's window has a
/// sheet, a dialog of cmux's blocks the whole window, or one of cmux's dialog cards (the approval card, a consent that
/// floats over every app) lies over the pane. Not every child window of cmux's covers: its overlay host is one, the
/// size of the window, for as long as the window shows. A window that is minimized, on another Space or behind
/// another app is not the key one, which ``RemoteLayerMessage/Activation`` already says.
@MainActor
final class RemoteLayerPaneVisibility: NSObject {
    /// cmux put a card or panel of its own up, or took one away: panes read again whether one lies over them.
    static let coverChanged = CmuxFloatingDialogPanel.shownChanged

    /// Where cmux's dialog cards are on screen now (tests replace it).
    var cards: @MainActor () -> [NSRect] = {
        NSApplication.shared.windows.filter { $0 is CmuxFloatingDialogPanel && $0.isVisible }.map(\.frame)
    }

    private weak var view: RemoteLayerPaneView?
    private weak var window: NSWindow?
    /// What the helper was told last. A helper that was told nothing takes the pane as shown and not covered.
    private var last = RemoteLayerMessage.Visibility(shown: true)

    init(view: RemoteLayerPaneView) {
        self.view = view
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(coverMayHaveChanged), name: Self.coverChanged, object: nil)
    }

    /// The pane's state now.
    static func state(inWindow: Bool, hidden: Bool, pane: NSRect, blocked: Bool, cards: [NSRect]) -> RemoteLayerMessage.Visibility {
        guard inWindow, !hidden else { return .init(shown: false) }
        return .init(shown: true, covered: blocked || cards.contains { $0.intersects(pane) })
    }

    /// A new helper connected (`hello`): it takes the pane as shown and not covered until told otherwise.
    func helloSent() {
        last = .init(shown: true)
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            // main-proof: blocks performed on RunLoop.main run on the main thread
            MainActor.assumeIsolated { self?.report() }
        }
    }

    /// The view moved to `window` (nil: out of its window).
    func follow(_ window: NSWindow?) {
        if window !== self.window {
            let center = NotificationCenter.default
            // Key: a dialog of cmux's that blocks the window takes the keyboard from it, and gives it back.
            for name in [NSWindow.didMoveNotification, NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
                         NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
                if let old = self.window { center.removeObserver(self, name: name, object: old) }
                if let window { center.addObserver(self, selector: #selector(windowChanged), name: name, object: window) }
            }
            self.window = window
        }
        report()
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
        last = state
        view.session?.sendState(.visibility(state))
    }

    /// The window moved, a sheet of cmux's came or went, or the keyboard went to or from the window: AppKit posts
    /// these on the main thread. A sheet is attached, and a dialog listed, by the end of the turn.
    @objc private func windowChanged() {
        view?.reportGeometry()
        coverMayHaveChanged()
    }

    /// A card is placed in the turn it is shown in: read once that turn is over.
    @objc private func coverMayHaveChanged() {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            // main-proof: blocks performed on RunLoop.main run on the main thread
            MainActor.assumeIsolated { self?.report() }
        }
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
