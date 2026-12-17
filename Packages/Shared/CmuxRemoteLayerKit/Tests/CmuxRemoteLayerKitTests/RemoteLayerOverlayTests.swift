import AppKit
import CmuxRemoteLayerWire
import Testing
@testable import CmuxRemoteLayerKit

@Suite("Where a popover, a sheet or an alert goes over the pane")
struct RemoteLayerOverlayPlacementTests {
    let pane = NSRect(x: 100, y: 200, width: 400, height: 300)

    @Test("a sheet and a modal panel are centered in the pane")
    @MainActor func centered() {
        let sheet = RemoteLayerOverlays.place(NSRect(x: 900, y: 900, width: 200, height: 100), kind: .sheet, in: pane)
        #expect(sheet == NSRect(x: 200, y: 300, width: 200, height: 100))
        let modal = RemoteLayerOverlays.place(NSRect(x: 0, y: 0, width: 260, height: 140), kind: .modal, in: pane)
        #expect(modal == NSRect(x: 170, y: 280, width: 260, height: 140))
    }

    @Test("a popover stays where AppKit anchored it when it lies in the pane, and moves just inside when it does not")
    @MainActor func popoverKeptInside() {
        let inside = NSRect(x: 150, y: 250, width: 120, height: 80)
        #expect(RemoteLayerOverlays.place(inside, kind: .attached, in: pane) == inside)
        let pastRight = RemoteLayerOverlays.place(NSRect(x: 450, y: 250, width: 120, height: 80), kind: .attached, in: pane)
        #expect(pastRight == NSRect(x: 380, y: 250, width: 120, height: 80))
        let below = RemoteLayerOverlays.place(NSRect(x: 150, y: 150, width: 120, height: 80), kind: .attached, in: pane)
        #expect(below.minY == 200)
    }

    @Test("one larger than the pane keeps its top left in the pane")
    @MainActor func largerThanThePane() {
        let big = RemoteLayerOverlays.place(NSRect(x: 0, y: 0, width: 600, height: 500), kind: .sheet, in: pane)
        #expect(big.minX == 100)
        #expect(big.maxY == 500)
    }
}

/// Counts presses of a button in an overlay.
@MainActor
final class PressCounter: NSObject {
    var presses = 0
    var onPress: (@MainActor () -> Void)?
    @objc func press(_ sender: Any?) {
        presses += 1
        onPress?()
    }
}

@Suite("Popovers, sheets and panels over the pane", .serialized)
@MainActor
struct RemoteLayerOverlayTests {
    /// A pane window on screen with a button in it, its overlays and its input. Nil without a window server.
    @MainActor struct Rig {
        let pane: RemoteLayerWindow
        let anchor: NSButton
        let overlays: RemoteLayerOverlays
        let input: RemoteLayerInput
        var rect: NSRect { pane.frame }

        /// The pane point (points from its top left) of a point on screen.
        func panePoint(_ screen: NSPoint) -> (x: Double, y: Double) {
            (screen.x - rect.minX, rect.maxY - screen.y)
        }
    }

    static func rig() -> Rig? {
        RemoteLayerApplication.adopt(.shared)
        guard let screen = NSScreen.screens.first else { return nil }
        let pane = RemoteLayerWindow(size: NSSize(width: 480, height: 360))
        pane.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 60, y: screen.visibleFrame.minY + 60))
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        let anchor = NSButton(title: "Anchor", target: nil, action: nil)
        anchor.frame = NSRect(x: 200, y: 160, width: 80, height: 28)
        content.addSubview(anchor)
        pane.contentView = content
        pane.hostActive = true
        pane.hostFocused = true
        pane.orderFrontRegardless()
        let overlays = RemoteLayerOverlays(pane: pane) { [weak pane] in pane?.frame ?? .zero }
        let input = RemoteLayerInput(window: pane)
        input.overlays = overlays
        return Rig(pane: pane, anchor: anchor, overlays: overlays, input: input)
    }

    /// Handles the events waiting in the application's queue, as its run loop would.
    static func pump() {
        while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.02), inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
    }

    static func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<150 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
            pump()
        }
    }

    static func click(_ rig: Rig, at screen: NSPoint) {
        let point = rig.panePoint(screen)
        rig.input.mouse(.init(seq: 1, kind: .down, x: point.x, y: point.y, clicks: 1, pressure: 1))
        rig.input.mouse(.init(seq: 2, kind: .up, x: point.x, y: point.y, clicks: 1))
        pump()
    }

    static func center(of view: NSView) -> NSPoint {
        guard let window = view.window else { return .zero }
        let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
        return NSPoint(x: rect.midX, y: rect.midY)
    }

    @Test("a popover shows above cmux inside the pane, reads as key, takes the pane's clicks and closes on a click outside")
    func popover() async throws {
        guard let rig = Self.rig() else { return }
        defer { rig.pane.close() }
        RemoteLayerOverlayKeying.install()
        let counter = PressCounter()
        let controller = NSViewController()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 60))
        let button = NSButton(title: "In Popover", target: counter, action: #selector(PressCounter.press(_:)))
        button.frame = NSRect(x: 20, y: 16, width: 120, height: 28)
        view.addSubview(button)
        controller.view = view
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = view.frame.size
        popover.behavior = .transient
        popover.animates = false
        rig.overlays.start()
        popover.show(relativeTo: rig.anchor.bounds, of: rig.anchor, preferredEdge: .maxY)
        try await Self.until { !rig.overlays.current().isEmpty }
        rig.overlays.sync()

        let found = rig.overlays.current()
        let window = try #require(found.first?.window, "no overlay found; child windows: \(rig.pane.childWindows ?? []), the popover's window: \(String(describing: view.window))")
        #expect(found.first?.kind == .attached)
        #expect(window === view.window)
        #expect(window.ignoresMouseEvents)
        #expect(rig.pane.level == .popUpMenu)
        #expect(rig.rect.contains(window.frame), "popover \(window.frame) pane \(rig.rect)")
        #expect(!rig.overlays.blocksPane)
        // It has the pane's keyboard, and looks it; the pane's own window does not meanwhile.
        #expect(rig.overlays.keyTarget === window)
        #expect(window.isKeyWindow)
        #expect(!rig.pane.isKeyWindow)
        #expect(rig.input.keyWindow === window)

        // cmux's click over the popover's button presses it.
        Self.click(rig, at: Self.center(of: button))
        try await Self.until { counter.presses == 1 }
        #expect(counter.presses == 1)
        #expect(popover.isShown)

        // A click in the pane outside it closes it.
        Self.click(rig, at: NSPoint(x: rig.rect.minX + 10, y: rig.rect.minY + 10))
        try await Self.until { !popover.isShown }
        #expect(!popover.isShown)
        try await Self.until { rig.overlays.current().isEmpty }
        rig.overlays.sync()
        #expect(rig.overlays.windows.isEmpty)
        #expect(rig.pane.level == .normal)
        #expect(rig.pane.isKeyWindow)
        #expect(rig.input.keyWindow === rig.pane)
    }

    @Test("a popover closes when the pane turns away, and one the app closes itself stays")
    func popoverClosesWithThePane() async throws {
        guard let rig = Self.rig() else { return }
        defer { rig.pane.close() }
        rig.overlays.start()
        func make(_ behavior: NSPopover.Behavior) -> NSPopover {
            let controller = NSViewController()
            controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
            let popover = NSPopover()
            popover.contentViewController = controller
            popover.behavior = behavior
            popover.animates = false
            return popover
        }
        let transient = make(.transient)
        transient.show(relativeTo: rig.anchor.bounds, of: rig.anchor, preferredEdge: .maxY)
        try await Self.until { transient.isShown && !rig.overlays.current().isEmpty }
        rig.overlays.closeTransient()
        try await Self.until { !transient.isShown }
        #expect(!transient.isShown)

        let kept = make(.applicationDefined)
        kept.show(relativeTo: rig.anchor.bounds, of: rig.anchor, preferredEdge: .minY)
        try await Self.until { kept.isShown && !rig.overlays.current().isEmpty }
        rig.overlays.closeTransient()
        Self.pump()
        #expect(kept.isShown)
        // While the pane is not the person's to see it is transparent, and back when it is.
        rig.overlays.sync()
        let window = try #require(rig.overlays.windows.first)
        rig.overlays.covered = true
        #expect(window.alphaValue == 0)
        #expect(rig.overlays.window(at: NSPoint(x: window.frame.midX, y: window.frame.midY)) == nil)
        rig.overlays.covered = false
        #expect(window.alphaValue == 1)
        rig.overlays.shown = false
        #expect(window.alphaValue == 0)
        rig.overlays.shown = true
        rig.pane.hostActive = false
        rig.overlays.stateChanged()
        #expect(window.alphaValue == 0)
        kept.close()
    }

    @Test("a sheet is centered in the pane, blocks the pane's own view, and its button ends it")
    func sheet() async throws {
        guard let rig = Self.rig() else { return }
        defer { rig.pane.close() }
        let counter = PressCounter()
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120), styleMask: [.titled], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        let done = NSButton(title: "Done", target: counter, action: #selector(PressCounter.press(_:)))
        done.frame = NSRect(x: 130, y: 16, width: 90, height: 28)
        sheet.contentView?.addSubview(done)
        counter.onPress = { [weak pane = rig.pane] in pane?.endSheet(sheet) }
        let ends = PressCounter()
        rig.pane.beginSheet(sheet) { _ in
            // main-proof: AppKit ends a sheet on the main thread
            MainActor.assumeIsolated { ends.presses += 1 }
        }
        try await Self.until { !rig.overlays.current().isEmpty }
        // AppKit slides a sheet into place over a few frames: placed once it has stopped.
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(20))
            Self.pump()
        }
        rig.overlays.sync()
        let found = rig.overlays.current()
        #expect(found.first?.window === sheet, "found \(found.map(\.window)), sheets \(rig.pane.sheets)")
        #expect(found.first?.kind == .sheet)
        #expect(rig.overlays.blocksPane)
        #expect(abs(sheet.frame.midX - rig.rect.midX) <= 1 && abs(sheet.frame.midY - rig.rect.midY) <= 1, "sheet \(sheet.frame) pane \(rig.rect)")
        #expect(sheet.ignoresMouseEvents)
        #expect(rig.overlays.keyTarget === sheet)
        // The pane's own view is under a sheet: a point outside the sheet goes nowhere.
        let outside = rig.panePoint(NSPoint(x: rig.rect.minX + 8, y: rig.rect.minY + 8))
        #expect(rig.input.route(x: outside.x, y: outside.y) == nil)
        let inside = rig.panePoint(Self.center(of: done))
        #expect(rig.input.route(x: inside.x, y: inside.y)?.window === sheet)

        Self.click(rig, at: Self.center(of: done))
        try await Self.until { ends.presses == 1 }
        #expect(counter.presses == 1)
        #expect(ends.presses == 1)
        try await Self.until { rig.overlays.current().isEmpty }
        rig.overlays.sync()
        #expect(!rig.overlays.blocksPane)
        #expect(rig.pane.level == .normal)
    }

    @Test("the pointer over an overlay hovers its views, and the pane's when it leaves; its controls join the tree")
    func hoverAndTree() throws {
        guard let rig = Self.rig() else { return }
        defer { rig.pane.close() }
        let panel = NSPanel(contentRect: NSRect(x: rig.rect.minX + 40, y: rig.rect.minY + 40, width: 160, height: 100), styleMask: [.borderless],
                            backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        let zone = CountingView(frame: NSRect(x: 0, y: 0, width: 160, height: 100))
        let button = NSButton(title: "Overlay Button", target: nil, action: nil)
        button.frame = NSRect(x: 20, y: 20, width: 120, height: 28)
        zone.addSubview(button)
        panel.contentView = zone
        let under = CountingView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        rig.pane.contentView?.addSubview(under, positioned: .below, relativeTo: nil)
        rig.pane.addChildWindow(panel, ordered: .above)
        rig.overlays.sync()
        #expect(rig.overlays.windows.first === panel)

        let over = rig.panePoint(NSPoint(x: panel.frame.minX + 150, y: panel.frame.minY + 90))
        rig.input.mouse(.init(seq: 1, kind: .moved, x: over.x, y: over.y))
        #expect(zone.entered == 1)
        #expect(under.entered == 0)
        let beside = rig.panePoint(NSPoint(x: rig.rect.maxX - 20, y: rig.rect.maxY - 20))
        rig.input.mouse(.init(seq: 2, kind: .moved, x: beside.x, y: beside.y))
        #expect(zone.exited == 1)
        #expect(under.entered == 1)

        let accessibility = RemoteLayerAccessibility(window: rig.pane)
        accessibility.extraRoots = { rig.overlays.contentViews }
        let node = try #require(accessibility.snapshot().first { $0.label == "Overlay Button" })
        // Where it is over the pane, from the pane's top left.
        let expected = rig.panePoint(NSPoint(x: panel.frame.minX + 20, y: panel.frame.minY + 48))
        #expect(abs(node.x - expected.x) <= 8 && abs(node.y - expected.y) <= 8, "node \(node.x),\(node.y) expected \(expected)")
        rig.pane.removeChildWindow(panel)
        panel.close()
    }

    @Test("the overlay with the pane's keyboard reads as key, no other window does, and it is freed as any window")
    func keying() {
        #expect(RemoteLayerOverlayKeying.install())
        var held: NSPanel? = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        held?.isReleasedWhenClosed = false
        let other = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        defer {
            // Freed here: AppKit removes its own observers of the window, which a changed class once broke.
            RemoteLayerOverlayKeying.key = nil
            RemoteLayerOverlayKeying.hostKey = false
            held = nil
        }
        guard let panel = held else { return }
        #expect(panel.className == "NSPanel")
        #expect(!panel.isKeyWindow)
        RemoteLayerOverlayKeying.key = panel
        RemoteLayerOverlayKeying.hostKey = true
        #expect(!other.isKeyWindow)
        RemoteLayerOverlayKeying.hostKey = true
        #expect(panel.isKeyWindow)
        RemoteLayerOverlayKeying.hostKey = false
        #expect(!panel.isKeyWindow)
        RemoteLayerOverlayKeying.hostKey = true
        RemoteLayerOverlayKeying.key = nil
        #expect(!panel.isKeyWindow)
    }
}
