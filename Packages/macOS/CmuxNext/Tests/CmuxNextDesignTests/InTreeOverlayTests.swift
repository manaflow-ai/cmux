import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import CmuxNextWakeups
import Testing

/// In-tree pages' overlay backend (plans/cmux-next/in-tree-pages.md, Overlays): with the mode on, a window's overlays
/// are plain views on top of its content view, not an `OverlayHostPanel`. A click goes by the window's own hit test,
/// from its frame view down, the way AppKit sends it; nothing is taken from below and no panel orders in. With the mode
/// off the same presenters use the panel, as before.
@MainActor @Suite(.closesItsWindows, .serialized, .inTreePagesHeld) struct InTreeOverlayTests {
    private static func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // A pane under the overlays: what a click outside every overlay must reach.
        let pane = NSView(frame: window.contentView?.bounds ?? .zero)
        pane.identifier = NSUserInterfaceItemIdentifier("pane")
        pane.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(pane)
        window.orderFrontRegardless()
        return window
    }

    /// Runs `body` with in-tree pages on (an engine with the calls) or off, and gives the mode back unlatched (the
    /// process default) after it.
    private static func inTree<T>(_ on: Bool = true, _ body: () throws -> T) rethrows -> T {
        InTreePages.shared.setForTesting(requested: on, engine: on ? .supported : .unknown)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        return try body()
    }

    private static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    private static let spec = CmuxDialogSpec(
        title: "Close \u{201C}IOS INTERNAL CI\u{201D}?", lines: ["Still running: claude."],
        fields: [.check(id: "dont-ask-again", title: "Don\u{2019}t ask again", on: false)],
        buttons: [.cancel("Cancel"), CmuxDialogButton(id: "confirm", title: "Close", role: .destructive)],
        identifier: "cmux.dialog.confirmation")

    /// The window's own hit test at `point` (window coordinates), from its frame view: what AppKit sends a click to.
    private static func hit(_ window: NSWindow, at point: NSPoint) -> NSView? {
        guard let frame = window.contentView?.superview else { return nil }
        return frame.hitTest(frame.convert(point, from: nil))
    }

    private static func middle(of view: NSView) -> NSPoint {
        view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    private static func visiblePanels(of window: NSWindow) -> [NSWindow] {
        (window.childWindows ?? []).filter { $0 is OverlayHostPanel && $0.isVisible }
    }

    @Test func pageDialogCoversTheEdgesBelowTheTitlebarWhenResized() {
        for size in [NSSize(width: 1100, height: 720), NSSize(width: 800, height: 540)] {
            let bounds = NSRect(origin: .zero, size: size)
            let region = NSRect(x: 0, y: 0, width: size.width, height: size.height - 38)
            var options = OverlayOptions(kind: .dialog, anchor: region, isModal: true)
            let normal = WindowOverlayHost.origin(for: region.size, options: options, in: bounds)
            #expect(normal == region.origin)
            options.pinsToAnchor = true
            #expect(WindowOverlayHost.origin(for: region.size, options: options, in: bounds) == region.origin)
        }
    }

    /// A dialog's view fills its window and centers the card in it. The 8 pt inset other overlays keep from the
    /// window's edges pushed that view, and every dialog's card, 8 pt right of and above the center.
    @Test func aWindowDialogIsCenteredInItsWindow() {
        let window = NSRect(x: 0, y: 0, width: 1100, height: 720)
        let options = OverlayOptions(kind: .dialog, anchor: window, isModal: true)
        #expect(WindowOverlayHost.origin(for: window.size, options: options, in: window) == .zero)
        #expect(WindowOverlayHost.origin(for: NSSize(width: 432, height: 125), options: options, in: window) == NSPoint(x: 334, y: 297.5))
    }

    @Test func aDialogShowsOnTheWindowItselfWithNoPanel() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            let card = try #require(center.dialog(id)?.view)
            let host = try #require(WindowOverlayHost.existingHost(for: window))
            #expect(card.window === window, "the card is in \(card.window.map { String(describing: type(of: $0)) } ?? "no window")")
            #expect(host.isRootInWindow)
            #expect(window.contentView?.subviews.last === host.panel.root, "the overlays are not on top of the window's content")
            #expect(Self.visiblePanels(of: window).isEmpty, "an overlay panel ordered in")
        }
    }

    @Test func everyControlOfTheCardIsWhatTheWindowsHitTestFinds() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            let card = try #require(center.dialog(id)?.view)
            card.layoutSubtreeIfNeeded()
            for name in ["cmux.dialog.button.confirm", "cmux.dialog.button.cancel", "cmux.dialog.field.dont-ask-again"] {
                let control = try #require(Self.all(card).first { $0.identifier?.rawValue == name })
                let hit = Self.hit(window, at: Self.middle(of: control))
                #expect(hit.map { $0 === control || $0.isDescendant(of: control) } == true,
                        "\(name): the click hits \(hit.map { String(describing: type(of: $0)) } ?? "nothing")")
            }
        }
    }

    @Test func aClickOnCloseAnswersClose() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            var answer: CmuxDialogAnswer?
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { answer = $0 }
            defer { center.dismiss(id) }
            let card = try #require(center.dialog(id)?.view)
            card.layoutSubtreeIfNeeded()
            let close = try #require(Self.all(card).first { $0.identifier?.rawValue == "cmux.dialog.button.confirm" })
            var reached = Self.hit(window, at: Self.middle(of: close))
            while let view = reached, !(view is NSControl) { reached = view.superview }
            let control = try #require(reached as? NSControl)
            #expect(control === close)
            control.performClick(nil)
            #expect(answer?.button == "confirm")
        }
    }

    /// A dimming dialog blocks the whole window: a click beside the card reaches no pane under it.
    @Test func aDimmingDialogTakesEveryClickOfTheWindow() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            let hit = Self.hit(window, at: NSPoint(x: 10, y: 10))
            #expect(hit.map { $0.identifier?.rawValue == "pane" } != true, "a click beside a dimming dialog reached the pane")
        }
    }

    /// A toast takes the mouse over itself only: beside it the pane under the overlays gets the click.
    @Test func outsideANonModalOverlayThePaneTakesTheClick() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let host = WindowOverlayHost.host(for: window)
            let toast = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
            let handle = host.present(toast, options: OverlayOptions(kind: .toast, anchor: NSRect(x: 600, y: 400, width: 1, height: 1)))
            defer { handle.dismiss() }
            let onToast = Self.hit(window, at: Self.middle(of: toast))
            #expect(onToast.map { $0 === toast || $0.isDescendant(of: toast) } == true,
                    "a click on the toast hits \(onToast.map { String(describing: type(of: $0)) } ?? "nothing")")
            let beside = Self.hit(window, at: NSPoint(x: 20, y: 20))
            #expect(beside?.identifier?.rawValue == "pane", "a click beside the toast hits \(beside.map { String(describing: type(of: $0)) } ?? "nothing")")
            #expect(Self.visiblePanels(of: window).isEmpty)
        }
    }

    /// `debug.toast` reports the toasts drawn over a window from the overlay root, wherever it is: on the window with the
    /// mode on (the panel then keeps an empty content view, and the report was empty), in the panel with it off.
    @Test(arguments: [true, false]) func theToastReportFindsTheToastInEitherMode(inTree on: Bool) throws {
        try Self.inTree(on) {
            let window = Self.window()
            defer { window.close() }
            let host = WindowOverlayHost.host(for: window)
            let toast = CmuxToastView(toast: CmuxToast(id: "t", message: "Saved"))
            toast.frame = NSRect(x: 0, y: 0, width: 200, height: 60)
            let handle = host.present(toast, options: OverlayOptions(kind: .toast, anchor: NSRect(x: 600, y: 400, width: 1, height: 1)))
            defer { handle.dismiss() }
            #expect(host.isRootInWindow == on)
            #expect(CmuxToastOverlayHost.drawnToastFrames(in: window) == [toast.convert(toast.bounds, to: nil)])
        }
    }

    /// Nothing is taken from below in the mode: the window's own dispatch is the only route.
    @Test func noEventIsTakenFromBelow() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            let card = try #require(center.dialog(id)?.view)
            let before = InTreePages.shared.guards.takeEventFromBelow
            let press = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: Self.middle(of: card), modifierFlags: [],
                                                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 0, clickCount: 1, pressure: 1))
            #expect(!WindowOverlayHost.takeEventFromBelow(press, in: window))
            #expect(InTreePages.shared.guards.takeEventFromBelow == before)
        }
    }

    /// A modal overlay takes the window's own first responder; the window stays the key candidate.
    @Test func aModalDialogTakesTheWindowsFirstResponder() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            let host = try #require(WindowOverlayHost.existingHost(for: window))
            let responder = window.firstResponder as? NSView
            #expect(responder.map { $0.isDescendant(of: host.panel.root) } == true,
                    "the window's first responder is \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        }
    }

    /// The overlays leave the window with the last one; the root goes back where it was.
    @Test func theRootLeavesTheWindowWithTheLastOverlay() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            let host = try #require(WindowOverlayHost.existingHost(for: window))
            center.dismiss(id)
            host.endStaleFades()
            host.syncPanel()
            if host.fadingOut == 0 { #expect(!host.isRootInWindow, "the overlay root stays on the window with no overlay") }
            #expect(Self.visiblePanels(of: window).isEmpty)
        }
    }

    /// With the switch on, a window's overlays stay on its panel until Chromium reports an engine with the in-tree
    /// calls, then move onto the window: the dialog keeps the keyboard, the panel leaves, and the root keeps the window
    /// observers after the panel's detach.
    @Test func theOverlaysMoveOntoTheWindowWhenTheEngineReportsTheCalls() async throws {
        InTreePages.shared.setForTesting(requested: true, engine: .unknown)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let window = Self.window()
        defer { window.close() }
        let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
        let id = center.present(Self.spec, in: .window(window)) { _ in }
        defer { center.dismiss(id) }
        let card = try #require(center.dialog(id)?.view)
        let host = try #require(WindowOverlayHost.existingHost(for: window))
        #expect(card.window is OverlayHostPanel, "the overlays went onto the window before the engine reported the calls")
        #expect(!host.isRootInWindow)

        InTreePages.shared.engineResolved(.supported)

        #expect(card.window === window, "the card stayed in the panel once the engine had the calls")
        #expect(window.contentView?.subviews.last === host.panel.root)
        let responder = window.firstResponder as? NSView
        #expect(responder.map { $0.isDescendant(of: host.panel.root) } == true,
                "the dialog lost the keyboard in the move: \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        for _ in 0..<2 { await Self.afterFrameCommit() }
        #expect(Self.visiblePanels(of: window).isEmpty, "the panel stayed after the move")
        // The panel's detach leaves the window observers the overlays on the window use (moves, full screen, screens).
        #expect(!host.windowObservers.isEmpty, "the panel's detach stopped the window observers of the overlays")
    }

    /// A modal dialog presented in-window gives the keyboard back to what had it when it closes (the pane here),
    /// not to its own fading card.
    @Test func aModalDialogGivesTheKeyboardBackWhenItCloses() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let pane = KeyPane(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            window.contentView?.addSubview(pane)
            #expect(window.makeFirstResponder(pane))
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            let host = try #require(WindowOverlayHost.existingHost(for: window))
            #expect((window.firstResponder as? NSView)?.isDescendant(of: host.panel.root) == true)
            center.dismiss(id)
            #expect(window.firstResponder === pane,
                    "the keyboard went to \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        }
    }

    /// A view that takes the keyboard, as a terminal pane does.
    private final class KeyPane: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// Waits for the main run loop's next frame commit and the work queued after it (`AfterFrameCommit`).
    private static func afterFrameCommit() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in AfterFrameCommit().run { done.resume() } }
    }

    /// `debug.window_snapshot` paints Chromium's image of each page over the page's area, and with the mode on the
    /// overlays are views of the window under that paint: the App Store's install card
    /// (`cmux.dialog.pageConfirmation`) was missing from every shot of a page it showed over. The host names where
    /// its in-window overlays show, so the snapshot leaves them uncovered: the card, never the whole window.
    @Test func theInWindowOverlaysNameWhereTheyShowForAWindowImage() throws {
        try Self.inTree {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let install = CmuxDialogSpec(title: "Install Weather?", lines: ["Reaches api.open-meteo.com."],
                                         buttons: [.cancel("Cancel"), CmuxDialogButton(id: "confirm", title: "Install")],
                                         identifier: "cmux.dialog.pageConfirmation")
            let id = center.present(install, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            let region = try #require(center.dialog(id)?.view)
            region.layoutSubtreeIfNeeded()
            let host = try #require(WindowOverlayHost.existingHost(for: window))
            // A window change (the app's launch places the window) makes the dimmed region fill the window, as in
            // the app's shots (the whole page went unpainted: base red after the first fix).
            for handle in host.presentedHandles { handle.onWindowGeometryChange?() }
            let card = try #require(center.dialog(id)?.cardRect.map { region.convert($0, to: nil) })
            let rects = WindowOverlayHost.inWindowOverlayRects(of: window)
            #expect(rects.contains { $0.contains(NSPoint(x: card.midX, y: card.midY)) }, "the card is under the page's paint: \(rects)")
            // Points of the page beside the card, past the overlay's 8 pt inset.
            for beside in [NSPoint(x: 40, y: 40), NSPoint(x: 860, y: 560), NSPoint(x: card.midX, y: card.maxY + 30)] {
                #expect(!rects.contains { $0.contains(beside) }, "the page at \(beside) keeps its paint: \(rects)")
            }
        }
    }

    /// With the mode off the overlays are in the panel, which a window image composites over the pages already.
    @Test func withTheModeOffNoOverlayIsUnderAPagesPaint() throws {
        try Self.inTree(false) {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            #expect(WindowOverlayHost.inWindowOverlayRects(of: window).isEmpty)
        }
    }

    /// With the mode off the dialog shows in the overlay panel, as today.
    @Test func withTheModeOffTheDialogShowsInThePanel() throws {
        try Self.inTree(false) {
            let window = Self.window()
            defer { window.close() }
            let center = CmuxDialogCenter(host: CmuxDialogOverlayHost(activate: {}, isAppActive: { true }))
            let id = center.present(Self.spec, in: .window(window)) { _ in }
            defer { center.dismiss(id) }
            let card = try #require(center.dialog(id)?.view)
            #expect(card.window is OverlayHostPanel)
            #expect(WindowOverlayHost.existingHost(for: window)?.isRootInWindow == false)
        }
    }
}
