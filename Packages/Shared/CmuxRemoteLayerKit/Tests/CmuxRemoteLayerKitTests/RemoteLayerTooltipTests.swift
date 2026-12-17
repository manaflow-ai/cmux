import AppKit
import CmuxRemoteLayerWire
import SwiftUI
import Testing
@testable import CmuxRemoteLayerKit

/// A clock and a timer queue the test moves by hand.
@MainActor
final class ManualTimers {
    var now: TimeInterval = 100
    private var pending: [(at: TimeInterval, block: @MainActor () -> Void)] = []

    func schedule(_ delay: TimeInterval, _ block: @escaping @MainActor () -> Void) {
        pending.append((now + delay, block))
    }

    /// Moves the clock on by `seconds`, running what comes due, in order.
    func advance(_ seconds: TimeInterval) {
        let target = now + seconds
        while let index = pending.indices.filter({ pending[$0].at <= target }).min(by: { pending[$0].at < pending[$1].at }) {
            let next = pending.remove(at: index)
            now = max(now, next.at)
            next.block()
        }
        now = target
    }
}

@Suite("When a tooltip shows and goes")
@MainActor
struct RemoteLayerTooltipTimingTests {
    /// Two areas side by side, 100 points each, and nothing right of them.
    static let first = RemoteLayerTooltipHit(text: "First", area: NSRect(x: 0, y: 0, width: 100, height: 100))
    static let second = RemoteLayerTooltipHit(text: "Second", area: NSRect(x: 100, y: 0, width: 100, height: 100))

    @MainActor final class Shown {
        var tips: [String?] = []
        var pointers: [NSPoint] = []
        var lookups = 0
    }

    static func make() -> (RemoteLayerTooltips, ManualTimers, Shown, NSWindow) {
        let timers = ManualTimers()
        let shown = Shown()
        let tooltips = RemoteLayerTooltips(timing: .init(initial: 1.5), now: { timers.now }, schedule: { timers.schedule($0, $1) },
                                           resolve: { _, point in
                                               shown.lookups += 1
                                               return point.x < 100 ? first : (point.x < 200 ? second : nil)
                                           }, present: { hit, pointer in
                                               shown.tips.append(hit?.text)
                                               shown.pointers.append(pointer)
                                           })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return (tooltips, timers, shown, window)
    }

    static func move(_ tooltips: RemoteLayerTooltips, _ window: NSWindow, _ x: CGFloat) {
        tooltips.moved(in: window, to: NSPoint(x: x, y: 50), screen: NSPoint(x: x, y: 50))
    }

    @Test("it shows once the pointer has rested for the delay, where the pointer is, and looks nothing up before")
    func showsAfterTheRest() {
        let (tooltips, timers, shown, window) = Self.make()
        Self.move(tooltips, window, 40)
        timers.advance(1.4)
        #expect(shown.tips.isEmpty)
        #expect(shown.lookups == 0)
        timers.advance(0.2)
        #expect(shown.tips == ["First"])
        #expect(shown.pointers == [NSPoint(x: 40, y: 50)])
        #expect(tooltips.shown == Self.first)
    }

    @Test("a pointer that keeps moving starts the rest again, and no move looks anything up")
    func movingStartsTheRestAgain() {
        let (tooltips, timers, shown, window) = Self.make()
        Self.move(tooltips, window, 10)
        for step in 1...10 {
            timers.advance(0.3)
            Self.move(tooltips, window, 10 + CGFloat(step))
        }
        #expect(shown.tips.isEmpty)
        #expect(shown.lookups == 0)
        timers.advance(1.6)
        #expect(shown.tips == ["First"])
        #expect(shown.lookups == 1)
    }

    @Test("it stays while the pointer moves inside its area, goes when the pointer leaves, and the next comes sooner")
    func staysInItsAreaAndTheNextIsWarm() {
        let (tooltips, timers, shown, window) = Self.make()
        Self.move(tooltips, window, 40)
        timers.advance(1.6)
        Self.move(tooltips, window, 60)
        timers.advance(1)
        #expect(shown.tips == ["First"])
        Self.move(tooltips, window, 140)  // into the second area
        #expect(shown.tips == ["First", nil])
        timers.advance(0.3)  // the warm delay, not the initial one
        #expect(shown.tips == ["First", nil, "Second"])
    }

    @Test("a click takes it away, and its area shows none again until the pointer has left it")
    func aClickSpendsTheArea() {
        let (tooltips, timers, shown, window) = Self.make()
        Self.move(tooltips, window, 40)
        timers.advance(1.6)
        tooltips.acted()
        #expect(shown.tips == ["First", nil])
        Self.move(tooltips, window, 50)
        timers.advance(5)
        #expect(shown.tips == ["First", nil])
        Self.move(tooltips, window, 240)  // out of every area
        timers.advance(5)
        Self.move(tooltips, window, 50)
        timers.advance(1.6)
        #expect(shown.tips == ["First", nil, "First"])
    }

    @Test("a click before it shows keeps it from showing while the pointer stays there")
    func aClickBeforeItShows() {
        let (tooltips, timers, shown, window) = Self.make()
        Self.move(tooltips, window, 40)
        timers.advance(1)
        tooltips.acted()
        timers.advance(5)
        Self.move(tooltips, window, 45)
        timers.advance(5)
        #expect(shown.tips.isEmpty)
    }

    @Test("it goes when the pointer leaves the pane, when the pane turns away, and after its lifetime")
    func goesWithThePane() {
        let (tooltips, timers, shown, window) = Self.make()
        Self.move(tooltips, window, 40)
        timers.advance(1.6)
        tooltips.exited()
        #expect(shown.tips == ["First", nil])
        timers.advance(5)

        Self.move(tooltips, window, 140)
        timers.advance(1.6)
        tooltips.dismiss()  // the pane moved, lost the keyboard or was hidden
        #expect(shown.tips == ["First", nil, "Second", nil])
        timers.advance(5)

        Self.move(tooltips, window, 40)
        timers.advance(1.6)
        #expect(shown.tips.last == "First")
        timers.advance(10.1)
        #expect(shown.tips.last == .some(nil))
        #expect(tooltips.shown == nil)
    }

    @Test("none shows while a menu or a control has the pointer, or where there is none")
    func suspendedAndEmpty() {
        let (tooltips, timers, shown, window) = Self.make()
        Self.move(tooltips, window, 40)
        tooltips.suspended = true
        timers.advance(5)
        #expect(shown.tips.isEmpty)
        tooltips.suspended = false
        Self.move(tooltips, window, 250)  // no tooltip there
        timers.advance(5)
        #expect(shown.tips.isEmpty)
    }
}

/// A tooltip rect's owner, as a table gives each row its own words.
final class TipOwner: NSObject, NSViewToolTipOwner {
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        "Row at \(Int(point.x))"
    }
}

@Suite("Where a tooltip's words come from", .serialized)
@MainActor
struct RemoteLayerTooltipSourceTests {
    static func window(_ content: NSView, at origin: NSPoint = NSPoint(x: 60, y: 80)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: origin, size: content.frame.size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = content
        return window
    }

    @Test("a view's toolTip, for the view under the pointer or one around it, with the view's place on screen")
    func viewToolTip() throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let box = NSView(frame: NSRect(x: 20, y: 30, width: 120, height: 80))
        box.toolTip = "The box"
        let inner = NSButton(title: "Inner", target: nil, action: nil)
        inner.frame = NSRect(x: 10, y: 10, width: 60, height: 24)
        box.addSubview(inner)
        let plain = NSButton(title: "Own", target: nil, action: nil)
        plain.frame = NSRect(x: 200, y: 30, width: 60, height: 24)
        plain.toolTip = "Its own"
        content.addSubview(box)
        content.addSubview(plain)
        let window = Self.window(content)
        let source = RemoteLayerTooltipSource()

        let onInner = try #require(source.tooltip(in: window, at: NSPoint(x: 40, y: 50)))
        #expect(onInner.text == "The box")
        #expect(onInner.area == NSRect(x: 80, y: 110, width: 120, height: 80))
        #expect(source.tooltip(in: window, at: NSPoint(x: 220, y: 40))?.text == "Its own")
        #expect(source.tooltip(in: window, at: NSPoint(x: 160, y: 150)) == nil)
    }

    @Test("a tooltip rect's owner gives the words, until the rect is removed")
    func tooltipRects() throws {
        let rects = RemoteLayerTooltipRects.shared
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let window = Self.window(content)
        let owner = TipOwner()
        let tag = content.addToolTip(NSRect(x: 100, y: 100, width: 50, height: 20), owner: owner, userData: nil)
        #expect(rects.count(of: content) == 1)
        let source = RemoteLayerTooltipSource()
        let hit = try #require(source.tooltip(in: window, at: NSPoint(x: 110, y: 105)))
        #expect(hit.text == "Row at 110")
        #expect(hit.area == NSRect(x: 160, y: 180, width: 50, height: 20))
        #expect(source.tooltip(in: window, at: NSPoint(x: 20, y: 20)) == nil)
        content.removeToolTip(tag)
        #expect(rects.count(of: content) == 0)
        #expect(source.tooltip(in: window, at: NSPoint(x: 110, y: 105)) == nil)
        _ = content.addToolTip(NSRect(x: 0, y: 0, width: 10, height: 10), owner: owner, userData: nil)
        content.removeAllToolTips()
        #expect(rects.count(of: content) == 0)
    }

    struct Helped: View {
        var body: some View {
            VStack(spacing: 0) {
                Button("With help") {}
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .help("A SwiftUI tip")
                Text("Without")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @Test("SwiftUI's .help is found for the control that has it, and not beside it")
    func swiftUIHelp() async throws {
        RemoteLayerApplication.adopt(.shared)
        guard let screen = NSScreen.screens.first else { return }
        RemoteLayerAccessibility.enableClientAccessibility(RemoteLayerApplication.shared)
        _ = RemoteLayerTooltipRects.shared
        let window = RemoteLayerWindow(size: NSSize(width: 300, height: 200))
        window.setFrameOrigin(NSPoint(x: screen.frame.minX + 40, y: screen.frame.minY + 40))
        let host = NSHostingView(rootView: Helped())
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        let source = RemoteLayerTooltipSource()
        // The button fills the top half (window coordinates run up from the bottom).
        let onButton = NSPoint(x: 150, y: 150)
        var hit: RemoteLayerTooltipHit?
        for _ in 0..<100 where hit == nil {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            hit = source.tooltip(in: window, at: onButton)
        }
        let found = try #require(hit, "no tooltip for a SwiftUI .help; toolTip of the hit view: \(String(describing: host.hitTest(onButton)?.toolTip)), rects on the host: \(RemoteLayerTooltipRects.shared.count(of: host))")
        #expect(found.text == "A SwiftUI tip")
        #expect(found.area.contains(window.convertPoint(toScreen: onButton)))
        #expect(source.tooltip(in: window, at: NSPoint(x: 150, y: 40))?.text != "A SwiftUI tip")
    }
}

@Suite("Where a tooltip goes on screen")
struct RemoteLayerTooltipPlacementTests {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let size = NSSize(width: 200, height: 22)

    @Test("under the pointer and to its right")
    @MainActor func underThePointer() {
        let frame = RemoteLayerTooltipPanel.frame(size: size, pointer: NSPoint(x: 400, y: 500), screen: screen)
        #expect(frame == NSRect(x: 400, y: 458, width: 200, height: 22))
    }

    @Test("kept on the screen: moved left at its right edge, above the pointer at its bottom")
    @MainActor func keptOnScreen() {
        let right = RemoteLayerTooltipPanel.frame(size: size, pointer: NSPoint(x: 1400, y: 500), screen: screen)
        #expect(right.maxX == 1440)
        let bottom = RemoteLayerTooltipPanel.frame(size: size, pointer: NSPoint(x: 400, y: 10), screen: screen)
        #expect(bottom.minY == 22)
        #expect(screen.contains(bottom))
    }

    @Test("a pane on a second screen keeps its tooltip on that screen")
    @MainActor func secondScreen() {
        let second = NSRect(x: -1920, y: 200, width: 1920, height: 1080)
        let frame = RemoteLayerTooltipPanel.frame(size: size, pointer: NSPoint(x: -30, y: 210), screen: second)
        #expect(second.contains(frame))
    }

    @Test("the tip's window shows the words, takes no clicks and never hides with an inactive app")
    @MainActor func theWindow() throws {
        guard NSScreen.screens.first != nil else { return }
        let panel = RemoteLayerTooltipPanel()
        #expect(panel.window == nil)
        panel.show("Words", pointer: NSPoint(x: 300, y: 300))
        let window = try #require(panel.window as? NSPanel)
        #expect(panel.text == "Words")
        #expect(window.ignoresMouseEvents)
        #expect(!window.hidesOnDeactivate)
        #expect(!window.canBecomeKey)
        #expect(window.frame.width > 20 && window.frame.height > 10)
        panel.hide()
        #expect(panel.window == nil)
    }
}
