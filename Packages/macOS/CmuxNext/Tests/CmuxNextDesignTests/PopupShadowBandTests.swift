import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Regression proofs for the Liquid Glass popup shadow band (`PopupStyle.shadowMargin`):
/// - Liquid Glass (`NSGlassEffectView`) casts a wide system shadow that clipped into a sharp 8 pt
///   rectangle at the `NSPanel` window edge; `PopupStyle.shadowMargin` now reserves room for the
///   full shadow tail.
/// - Popup panels let their transparent shadow band overhang screen edges without shifting the card.
/// - Clicks and press-drag releases in the wider shadow band pass through to the window beneath and
///   never masquerade as clicks inside the popup card.
/// - Close animations still pivot on the card's edge rather than the outer shadow band.
@MainActor @Suite(.serialized, .closesItsWindows) struct PopupShadowBandTests {
    private final class ClickRecordingWindow: NSWindow {
        var received: [(NSEvent.EventType, NSPoint)] = []

        override func sendEvent(_ event: NSEvent) {
            if [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) {
                received.append((event.type, event.locationInWindow))
            }
            super.sendEvent(event)
        }
    }

    @Test func shadowMarginGivesLiquidGlassAndLayerShadowsRoom() {
        let style = PopupStyle.standard
        let layerTail = style.elevation.blur * 2 + style.elevation.offset
        #expect(style.shadowMargin >= layerTail)
        if Glass.isLiquidGlassAvailable {
            #expect(style.shadowMargin >= PopupStyle.liquidGlassShadowMargin)
            #expect(PopupStyle.liquidGlassShadowMargin >= 48)
        }
    }

    @Test(.enabled("needs a display") { !NSScreen.screens.isEmpty })
    func popupPanelsAllowTheirShadowBandToOverhangTheScreen() throws {
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let visible = screen.visibleFrame
        let card = CGRect(x: visible.maxX - 220, y: visible.maxY - 180, width: 220, height: 180)
        let desiredWindow = PopupStyle.standard.windowFrame(forCard: card)

        let popup = NativePopupPanel(identifier: "cmux.tests.shadow-overhang")
        popup.adoptPopupStyle(card: Glass.makeMenuPanel(content: NSView()))
        #expect(popup.constrainFrameRect(desiredWindow, to: screen) == desiredWindow)

        let dialog = CmuxFloatingDialogPanel(identifier: "cmux.tests.dialog-shadow-overhang")
        #expect(dialog.constrainFrameRect(desiredWindow, to: screen) == desiredWindow)
    }

    @Test(.enabled("needs a display") { !NSScreen.screens.isEmpty })
    func shadowBandPressForwardsToParentAndReleaseInBandClosesGlassMenu() throws {
        let parent = ClickRecordingWindow(contentRect: NSRect(x: 240, y: 240, width: 500, height: 400),
                                          styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFrontRegardless()
        defer { parent.closeAfterTest() }
        try #require(parent.screen != nil)

        let anchor = NSView(frame: NSRect(x: 220, y: 320, width: 28, height: 28))
        parent.contentView?.addSubview(anchor)

        let menu = NSMenu()
        menu.autoenablesItems = false
        let target = GlassMenuActionTarget()
        let item = menu.addItem(withTitle: "Settings…", action: #selector(GlassMenuActionTarget.run(_:)), keyEquivalent: "")
        item.target = target

        let glass = GlassMenu(menu: menu)
        defer { glass.close() }
        try #require(glass.show(from: anchor, preferred: .below, trailing: true))
        glass.panel.contentView?.layoutSubtreeIfNeeded()

        let card = glass.panel.popupCardFrame
        let bandPoint = CGPoint(x: card.minX - min(PopupStyle.standard.shadowMargin / 2, 12), y: card.midY)
        #expect(glass.panel.frame.contains(bandPoint), "test point must lie in the panel's shadow band")
        #expect(!card.contains(bandPoint), "test point must lie outside the card")

        // A mouse press delivered to the panel's shadow band forwards to the parent window below.
        let downInPanel = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: glass.panel.convertPoint(fromScreen: bandPoint),
            modifierFlags: [], timestamp: 0, windowNumber: glass.panel.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let upInPanel = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: glass.panel.convertPoint(fromScreen: bandPoint),
            modifierFlags: [], timestamp: 0, windowNumber: glass.panel.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        glass.panel.sendEvent(downInPanel)
        glass.panel.sendEvent(upInPanel)
        #expect(parent.received.map(\.0) == [.leftMouseDown, .leftMouseUp])

        // Releasing a tracked opening press in the shadow band closes the menu rather than treating
        // the band as inside the menu card.
        let releaseInBand = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: parent.convertPoint(fromScreen: bandPoint),
            modifierFlags: [], timestamp: 0, windowNumber: parent.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        glass.trackPress(releaseInBand)
        #expect(!glass.isShown)
    }

    @Test func closePivotAnchorsToCardEdgeNotShadowBand() throws {
        let panel = NativePopupPanel(identifier: "cmux.tests.pivot-card")
        let cardSize = CGSize(width: 220, height: 180)
        let cardScreen = CGRect(x: 300, y: 300, width: cardSize.width, height: cardSize.height)
        panel.adoptPopupStyle(card: Glass.makeMenuPanel(content: NSView()))
        panel.setFrame(PopupStyle.standard.windowFrame(forCard: cardScreen), display: false)
        panel.contentView?.layoutSubtreeIfNeeded()

        let anchorAbove = CGRect(x: cardScreen.maxX - 28, y: cardScreen.maxY + 4, width: 28, height: 28)
        let pivot = panel.popupPivot(toward: anchorAbove)
        let host = try #require(panel.contentView as? PopupHostView)
        #expect(abs(pivot.y - host.card.frame.maxY) < 0.5, "pivot sat on the outer shadow band instead of the card's top edge")
        #expect(pivot.x >= host.card.frame.minX && pivot.x <= host.card.frame.maxX)
    }

    @Test(.enabled("needs a display") { !NSScreen.screens.isEmpty })
    func lostKeysDuringShadowBandPressOnAnchorDoesNotScheduleDismiss() throws {
        let parent = ClickRecordingWindow(contentRect: NSRect(x: 240, y: 240, width: 500, height: 400),
                                          styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFrontRegardless()
        defer { parent.closeAfterTest() }
        try #require(parent.screen != nil)

        let anchor = NSView(frame: NSRect(x: 220, y: 320, width: 28, height: 28))
        parent.contentView?.addSubview(anchor)
        let panel = NativePopupPanel(identifier: "cmux.tests.shadow-lost-keys")
        panel.adoptPopupStyle(card: Glass.makeMenuPanel(content: NSView()))
        let host = NativePopupHost(panel: panel, notificationCenter: NotificationCenter())
        var dismissed = 0
        host.onDismiss = { dismissed += 1 }
        host.keepsOpen = { [weak anchor] event in
            guard let anchor, event.window === anchor.window else { return false }
            return anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
        }
        let anchorScreen = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        try #require(host.show(size: CGSize(width: 200, height: 120), anchor: anchorScreen, in: parent) != nil)
        defer { host.closePanel() }

        let anchorMid = CGPoint(x: anchorScreen.midX, y: anchorScreen.midY)
        let pressOnPanel = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: panel.convertPoint(fromScreen: anchorMid),
            modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        host.lostKeys(elsewhere: false, press: pressOnPanel)
        #expect(host.isShown)
        #expect(dismissed == 0)
        #expect(panel.passesPointer(atScreen: anchorMid), "shadow band should pass pointer hover through")
        #expect(!panel.passesPointer(atScreen: CGPoint(x: panel.popupCardFrame.midX, y: panel.popupCardFrame.midY)))
    }

    @Test func floatingDialogPassesShadowBandHoverThrough() throws {
        let dialog = CmuxFloatingDialogPanel(identifier: "cmux.tests.dialog-band-hover")
        defer { dialog.hide(); dialog.closeAfterTest() }
        let spec = CmuxDialogSpec(title: "Test", lines: ["Body"], buttons: [.ok()])
        dialog.show(spec) { _ in }
        let card = try #require(dialog.cardFrame)
        let bandPoint = CGPoint(x: card.minX - min(CmuxFloatingDialogPanel.shadowRoom / 2, 12), y: card.midY)
        #expect(dialog.passesPointer(atScreen: bandPoint))
        #expect(!dialog.passesPointer(atScreen: CGPoint(x: card.midX, y: card.midY)))
        let pressInBand = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: dialog.convertPoint(fromScreen: bandPoint),
            modifierFlags: [], timestamp: 0, windowNumber: dialog.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        dialog.sendEvent(pressInBand)
        #expect(!dialog.isKeyWindow, "clicking the shadow band around a floating dialog must not steal key focus")
    }

    @Test(.enabled("needs a display") { !NSScreen.screens.isEmpty })
    func zeroMoveCardClickForwardsDragAndUpAndRefCountsMouseMoved() throws {
        let owner = ClickRecordingWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 400),
                                         styleMask: [.titled], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        owner.acceptsMouseMovedEvents = false
        owner.orderFrontRegardless()
        defer { owner.closeAfterTest() }
        try #require(owner.screen != nil)

        final class RecordingPanel: NativePopupPanel {
            var events: [NSEvent.EventType] = []
            override func sendEvent(_ event: NSEvent) {
                if [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) { events.append(event.type) }
                super.sendEvent(event)
            }
        }
        let panelA = RecordingPanel(identifier: "cmux.tests.router-a")
        panelA.adoptPopupStyle(card: Glass.makeMenuPanel(content: NSView()))
        let cardA = CGRect(x: 260, y: 260, width: 160, height: 100)
        panelA.setFrame(PopupStyle.standard.windowFrame(forCard: cardA), display: false)
        owner.addChildWindow(panelA, ordered: .above)
        panelA.orderFront(nil)
        defer { owner.removeChildWindow(panelA); panelA.closeAfterTest() }

        let panelB = NativePopupPanel(identifier: "cmux.tests.router-b")
        panelB.adoptPopupStyle(card: Glass.makeMenuPanel(content: NSView()))
        panelB.setFrame(PopupStyle.standard.windowFrame(forCard: CGRect(x: 280, y: 260, width: 120, height: 80)), display: false)
        owner.addChildWindow(panelB, ordered: .above)
        panelB.orderFront(nil)
        defer { owner.removeChildWindow(panelB); panelB.closeAfterTest() }

        let routerA = PopupShadowBandMouseRouter()
        let routerB = PopupShadowBandMouseRouter()
        routerA.start(panel: panelA, ownerWindow: owner)
        routerB.start(panel: panelB, ownerWindow: owner)
        defer { routerA.stop(); routerB.stop() }
        #expect(owner.acceptsMouseMovedEvents)

        // Out-of-LIFO stop keeps ownerWindow.acceptsMouseMovedEvents true while routerB is active.
        panelA.ignoresMouseEvents = true
        let hitPoint = CGPoint(x: cardA.midX, y: cardA.midY)
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: owner.convertPoint(fromScreen: hitPoint),
                                                   modifierFlags: [], timestamp: 0, windowNumber: owner.windowNumber,
                                                   context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let drag = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: owner.convertPoint(fromScreen: hitPoint),
                                                   modifierFlags: [], timestamp: 0, windowNumber: owner.windowNumber,
                                                   context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: owner.convertPoint(fromScreen: hitPoint),
                                                 modifierFlags: [], timestamp: 0, windowNumber: owner.windowNumber,
                                                 context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        #expect(routerA.takeCardClickFromBelow(down))
        #expect(routerA.handleMonitored(drag) == nil)
        #expect(routerA.handleMonitored(up) == nil)
        #expect(panelA.events == [.leftMouseDown, .leftMouseDragged, .leftMouseUp])

        routerA.stop()
        #expect(owner.acceptsMouseMovedEvents, "stopping routerA early must not clobber routerB's claim")
        routerB.stop()
        #expect(!owner.acceptsMouseMovedEvents, "last router stop restores ownerWindow.acceptsMouseMovedEvents")
    }
}
