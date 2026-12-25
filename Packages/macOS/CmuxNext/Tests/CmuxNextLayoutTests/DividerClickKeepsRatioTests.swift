import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// A press and release on a split divider with no drag between them changes
/// nothing. Before, the release saved the ratio the divider was drawn at:
/// with a pane held at its minimum width in a narrow window, one click
/// replaced the stored ratio, so widening the window no longer brought the
/// person's split back (found by the 2026-10-21 QA spree, live in a tagged
/// build). A real drag still saves its ratio on release.
@MainActor
@Suite(.closesItsWindows)
struct DividerClickKeepsRatioTests {
    final class Panes: LayoutPaneContentProvider {
        func makeContentView(for pane: PaneID) -> NSView { NSView() }
    }

    final class Harness {
        let provider = Panes()
        let model: LayoutModel
        let root: LayoutRootView
        let window: NSWindow
        var ratios: [(Double, LayoutGesturePhase)] = []

        init() {
            _ = NSApplication.shared
            let columns = [LayoutColumn(id: "c0", width: 1, root: .split("x", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2")))]
            model = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .columns(columns))], activeScreenID: "s",
                                focusedPane: "p1")
            root = LayoutRootView(model: model, contentProvider: provider)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.contentView = root
            root.layoutSubtreeIfNeeded()
            model.intentHandler = { [unowned self] intent in
                if case .setSplitRatio(_, let ratio, _, let phase) = intent { ratios.append((ratio, phase)) }
            }
        }

        var handle: DividerHandleView {
            get throws { try #require(root.screenViews["s"]?.dividerViews[.split("x")]) }
        }

        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }

        func center() throws -> CGPoint {
            let handle = try handle
            return handle.convert(CGPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        }
    }

    @Test func aClickWithNoDragSavesNoRatio() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let handle = try harness.handle
        let point = try harness.center()
        handle.mouseDown(with: harness.event(.leftMouseDown, point))
        handle.mouseUp(with: harness.event(.leftMouseUp, point))
        #expect(harness.ratios.isEmpty, "a click on the divider sent \(harness.ratios)")
    }

    @Test func aDragStillSavesItsRatioOnRelease() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let handle = try harness.handle
        let start = try harness.center()
        let end = CGPoint(x: start.x - 200, y: start.y)
        handle.mouseDown(with: harness.event(.leftMouseDown, start))
        handle.mouseDragged(with: harness.event(.leftMouseDragged, end))
        handle.mouseUp(with: harness.event(.leftMouseUp, end))
        let ended = harness.ratios.filter { $0.1 == .ended }
        #expect(ended.count == 1)
        #expect((ended.first?.0 ?? 1) < 0.5)
    }

    @Test func appDeactivationMidDragCancelsGestureAndReleasesHold() throws {
        final class Follower: NSView, PaneResizeGestureFollowing {
            var activeChanges: [Bool] = []
            var releasedCount = 0
            override func viewWillMove(toWindow newWindow: NSWindow?) {
                paneResizeGestureFollowerWillMove(toWindow: newWindow)
                super.viewWillMove(toWindow: newWindow)
            }
            func paneResizeGestureDidChange(active: Bool) { activeChanges.append(active) }
            func paneResizeGestureReleased() { releasedCount += 1 }
        }
        final class FollowerPanes: LayoutPaneContentProvider {
            let follower = Follower()
            func makeContentView(for pane: PaneID) -> NSView { pane == "p1" ? follower : NSView() }
        }

        _ = NSApplication.shared
        let provider = FollowerPanes()
        let columns = [LayoutColumn(id: "c0", width: 1, root: .split("x", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2")))]
        let model = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .columns(columns))], activeScreenID: "s", focusedPane: "p1")
        let root = LayoutRootView(model: model, contentProvider: provider)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let center = NotificationCenter()
        _ = WindowKeyFamily.of(window, environment: WindowKeyEnvironment(center: center))
        defer { window.closeAfterTest() }
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        let screen = try #require(root.screenViews["s"])
        let handle = try #require(screen.dividerViews[.split("x")])
        let start = handle.convert(CGPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let moved = CGPoint(x: start.x - 120, y: start.y)

        handle.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: start, modifierFlags: [], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        handle.mouseDragged(with: NSEvent.mouseEvent(with: .leftMouseDragged, location: moved, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        #expect(handle.isDragging)
        #expect(handle.keyMonitor != nil && handle.deactivateToken != nil)
        #expect(model.isGestureActive)
        #expect(screen.activeDrag != nil)
        #expect(provider.follower.activeChanges == [true])

        center.post(name: NSApplication.didResignActiveNotification, object: NSApp)

        #expect(!handle.isDragging, "Cmd-Tab / app deactivation must end divider drag")
        #expect(handle.keyMonitor == nil && handle.deactivateToken == nil, "drag event monitor and deactivation observer must be removed")
        #expect(!model.isGestureActive, "layout gesture mode must not stay stuck")
        #expect(screen.activeDrag == nil)
        #expect(provider.follower.releasedCount == 1, "resize gesture hold must be released on cancel")
    }

    @Test func orphanedMouseUpAndStaleMouseDownCancelDividerDrag() async throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let screen = try #require(harness.root.screenViews["s"])
        let handle = try harness.handle
        let start = try harness.center()
        let moved = CGPoint(x: start.x - 100, y: start.y)

        // 1. Orphaned mouse-up (dispatched elsewhere, never reaching handle.mouseUp) with button up cancels after one turn.
        handle.mouseDown(with: harness.event(.leftMouseDown, start))
        handle.mouseDragged(with: harness.event(.leftMouseDragged, moved))
        #expect(handle.isDragging && harness.model.isGestureActive)
        _ = handle.dragMonitorSaw(harness.event(.leftMouseUp, moved))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!handle.isDragging, "orphaned mouse-up must cancel the drag")
        #expect(handle.keyMonitor == nil && handle.deactivateToken == nil)
        #expect(!harness.model.isGestureActive)
        #expect(screen.activeDrag == nil)

        // 2. Stale mouse-down while still dragging cancels immediately.
        handle.mouseDown(with: harness.event(.leftMouseDown, start))
        handle.mouseDragged(with: harness.event(.leftMouseDragged, moved))
        #expect(handle.isDragging && harness.model.isGestureActive)
        _ = handle.dragMonitorSaw(harness.event(.leftMouseDown, start))
        #expect(!handle.isDragging, "a new mouse-down while dragging must cancel the stale drag")
        #expect(handle.keyMonitor == nil && handle.deactivateToken == nil)
        #expect(!harness.model.isGestureActive)
        #expect(screen.activeDrag == nil)
    }
}
