import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
import Testing

/// Split-pane anchor calculation and coordinate conversion for `NSSharingServicePicker`
/// (manaflow-ai/cmux#77119): context-menu right-clicks, toolbar buttons, keyboard-shortcut
/// fallbacks, screen-point file menus, and element rects across flipped/unflipped views.
@MainActor @Suite(.closesItsWindows)
struct SharingPickerAnchorTests {
    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    private final class ToolbarHostView: NSView, ToolbarEdgeHosting {
        var toolbarPosition: ToolbarPosition = .top
        var showsToolbarRow = true
        var meetsTabStrip = false
    }

    private func makeSplitWindow() -> (window: NSWindow, leftPane: NSView, rightPane: NSView) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 120, width: 1200, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let leftPane = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let rightPane = NSView(frame: NSRect(x: 600, y: 0, width: 600, height: 800))
        root.addSubview(leftPane)
        root.addSubview(rightPane)
        window.contentView = root
        return (window, leftPane, rightPane)
    }

    // MARK: Pure geometry

    @Test func verticalEdgeMatchesFlipAndToolbarDirection() {
        #expect(SharingPickerAnchor.verticalEdge(isFlipped: false, opensUpward: false) == .minY)
        #expect(SharingPickerAnchor.verticalEdge(isFlipped: true, opensUpward: false) == .maxY)
        #expect(SharingPickerAnchor.verticalEdge(isFlipped: false, opensUpward: true) == .maxY)
        #expect(SharingPickerAnchor.verticalEdge(isFlipped: true, opensUpward: true) == .minY)
    }

    @Test func topLeftViewportCoordinatesConvertForUnflippedAndFlippedBounds() {
        let bounds = CGRect(x: 10, y: 20, width: 600, height: 760)
        let unflipped = SharingPickerAnchor.localPoint(fromTopLeft: CGPoint(x: 250, y: 120),
                                                       in: bounds, isFlipped: false)
        #expect(unflipped == CGPoint(x: 260, y: 660))

        let flipped = SharingPickerAnchor.localPoint(fromTopLeft: CGPoint(x: 250, y: 120),
                                                     in: bounds, isFlipped: true)
        #expect(flipped == CGPoint(x: 260, y: 140))
    }

    @Test func pointRectClampsInsideBoundsAndRejectsEmptyBounds() throws {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 760)
        #expect(SharingPickerAnchor.pointRect(at: CGPoint(x: 250, y: 640), in: bounds)
                == NSRect(x: 250, y: 640, width: 1, height: 1))
        // Out-of-bounds points clamp inside the pane instead of escaping into another split.
        #expect(SharingPickerAnchor.pointRect(at: CGPoint(x: -40, y: 900), in: bounds)
                == NSRect(x: 0, y: 759, width: 1, height: 1))
        #expect(SharingPickerAnchor.pointRect(at: CGPoint(x: 600, y: 760), in: bounds)
                == NSRect(x: 599, y: 759, width: 1, height: 1))
        // Non-finite coordinates fall back to the pane center rather than NaN.
        let nanRect = try #require(SharingPickerAnchor.pointRect(at: CGPoint(x: .nan, y: .infinity), in: bounds))
        #expect(bounds.contains(nanRect) && !nanRect.isEmpty)
        // Sub-point bounds still produce a non-empty rect inside bounds; empty bounds return nil.
        #expect(SharingPickerAnchor.pointRect(at: .zero, in: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
                == NSRect(x: 0, y: 0, width: 0.5, height: 0.5))
        #expect(SharingPickerAnchor.pointRect(at: CGPoint(x: 10, y: 10), in: .zero) == nil)
    }

    @Test func clampedRectPreservesVisibleIntersectionAndClampsZeroOrOffscreenRects() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
        // Fully inside stays intact.
        #expect(SharingPickerAnchor.clampedRect(NSRect(x: 50, y: 100, width: 120, height: 40), in: bounds)
                == NSRect(x: 50, y: 100, width: 120, height: 40))
        // Partially scrolled off the top clips to the visible portion.
        #expect(SharingPickerAnchor.clampedRect(NSRect(x: 50, y: -20, width: 120, height: 60), in: bounds)
                == NSRect(x: 50, y: 0, width: 120, height: 40))
        // Zero rect never passes NSRect.zero to AppKit.
        #expect(SharingPickerAnchor.clampedRect(.zero, in: bounds)
                == NSRect(x: 0, y: 0, width: 1, height: 1))
        // Completely offscreen rect clamps to the nearest pane edge.
        #expect(SharingPickerAnchor.clampedRect(NSRect(x: 500, y: 700, width: 40, height: 20), in: bounds)
                == NSRect(x: 399, y: 599, width: 1, height: 1))
        #expect(SharingPickerAnchor.clampedRect(NSRect(x: 10, y: 10, width: 20, height: 20), in: .zero) == nil)
    }

    @Test func paneFallbackRectRespectsOrientationAndDirection() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        // Top-trailing in an unflipped LTR pane (opens downward).
        #expect(SharingPickerAnchor.paneFallbackRect(in: bounds, isFlipped: false, opensUpward: false)
                == NSRect(x: 584, y: 784, width: 1, height: 1))
        // Bottom-trailing in an unflipped LTR pane (opens upward).
        #expect(SharingPickerAnchor.paneFallbackRect(in: bounds, isFlipped: false, opensUpward: true)
                == NSRect(x: 584, y: 16, width: 1, height: 1))
        // Top-trailing in a flipped LTR pane.
        #expect(SharingPickerAnchor.paneFallbackRect(in: bounds, isFlipped: true, opensUpward: false)
                == NSRect(x: 584, y: 16, width: 1, height: 1))
        // Top-trailing (leading X) in an unflipped RTL pane.
        #expect(SharingPickerAnchor.paneFallbackRect(in: bounds, isFlipped: false, opensUpward: false, isRightToLeft: true)
                == NSRect(x: 16, y: 784, width: 1, height: 1))
    }

    // MARK: Split-pane AppKit conversion

    @Test func contextMenuClickInRightSplitPaneConvertsIntoRightPaneCoordinates() throws {
        let (window, leftPane, rightPane) = makeSplitWindow()
        defer { window.close() }
        let browserContent = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 760))
        rightPane.addSubview(browserContent)

        let anchor = try #require(
            SharingPickerAnchor.forContextMenuClick(atTopLeft: CGPoint(x: 250, y: 120), in: browserContent)
        )
        #expect(anchor.view === browserContent)
        #expect(anchor.rect == NSRect(x: 250, y: 640, width: 1, height: 1))
        #expect(anchor.preferredEdge == .minY)

        // Window coordinates land inside the right split pane, never in the left split pane.
        let inWindow = anchor.view.convert(anchor.rect, to: nil)
        #expect(inWindow == NSRect(x: 850, y: 640, width: 1, height: 1))
        #expect(rightPane.frame.contains(inWindow))
        #expect(!leftPane.frame.intersects(inWindow))
    }

    @Test func contextMenuClickInFlippedSplitPaneKeepsTopDownYAndUsesMaxYEdge() throws {
        let (window, _, rightPane) = makeSplitWindow()
        defer { window.close() }
        let flippedContent = FlippedView(frame: NSRect(x: 0, y: 0, width: 600, height: 760))
        rightPane.addSubview(flippedContent)

        let anchor = try #require(
            SharingPickerAnchor.forContextMenuClick(atTopLeft: CGPoint(x: 180, y: 90), in: flippedContent)
        )
        #expect(anchor.view === flippedContent)
        #expect(anchor.rect == NSRect(x: 180, y: 90, width: 1, height: 1))
        #expect(anchor.preferredEdge == .maxY)
    }

    @Test func toolbarControlAnchorTracksButtonBoundsAndBottomToolbarEdge() throws {
        let (window, _, rightPane) = makeSplitWindow()
        defer { window.close() }
        let host = ToolbarHostView(frame: rightPane.bounds)
        let shareButton = NSButton(frame: NSRect(x: 556, y: 766, width: 28, height: 28))
        let overflowButton = NSButton(frame: NSRect(x: 520, y: 766, width: 28, height: 28))
        host.addSubview(shareButton)
        host.addSubview(overflowButton)
        rightPane.addSubview(host)

        // Top toolbar: anchors to the share button opening downward (.minY).
        let topAnchor = try #require(
            SharingPickerAnchor.forControl(shareButton, fallbackViews: [overflowButton], fallbackPane: host)
        )
        #expect(topAnchor.view === shareButton)
        #expect(topAnchor.rect == shareButton.bounds)
        #expect(topAnchor.preferredEdge == .minY)
        let topInWindow = topAnchor.view.convert(topAnchor.rect, to: nil)
        #expect(topInWindow == NSRect(x: 1156, y: 766, width: 28, height: 28))
        #expect(rightPane.frame.contains(topInWindow))

        // Bottom toolbar: opens upward (.maxY) toward the page.
        host.toolbarPosition = .bottom
        let bottomAnchor = try #require(
            SharingPickerAnchor.forControl(shareButton, fallbackViews: [overflowButton], fallbackPane: host)
        )
        #expect(bottomAnchor.preferredEdge == .maxY)

        // Hidden share button falls back to the visible overflow button.
        shareButton.isHidden = true
        let overflowAnchor = try #require(
            SharingPickerAnchor.forControl(shareButton, fallbackViews: [overflowButton], fallbackPane: host)
        )
        #expect(overflowAnchor.view === overflowButton)
        #expect(overflowAnchor.rect == overflowButton.bounds)

        // All toolbar buttons hidden (e.g. hidden toolbar + shortcut): falls back to pane inset.
        overflowButton.isHidden = true
        host.toolbarPosition = .top
        let paneAnchor = try #require(
            SharingPickerAnchor.forControl(shareButton, fallbackViews: [overflowButton], fallbackPane: host)
        )
        #expect(paneAnchor.view === host)
        #expect(paneAnchor.rect == NSRect(x: 584, y: 784, width: 1, height: 1))
        #expect(rightPane.frame.contains(paneAnchor.view.convert(paneAnchor.rect, to: nil)))
    }

    @Test func screenPointConversionClampsInsideRightSplitPane() throws {
        let (window, leftPane, rightPane) = makeSplitWindow()
        defer { window.close() }
        let insideRightScreen = window.convertPoint(toScreen: NSPoint(x: 920, y: 350))
        let insideAnchor = try #require(SharingPickerAnchor.forScreenPoint(insideRightScreen, in: rightPane))
        #expect(insideAnchor.view === rightPane)
        #expect(insideAnchor.rect == NSRect(x: 320, y: 350, width: 1, height: 1))
        #expect(rightPane.frame.contains(insideAnchor.view.convert(insideAnchor.rect, to: nil)))

        // A pointer that drifted over the left pane before async resolution still clamps inside rightPane.
        let driftedLeftScreen = window.convertPoint(toScreen: NSPoint(x: 120, y: 350))
        let clampedAnchor = try #require(SharingPickerAnchor.forScreenPoint(driftedLeftScreen, in: rightPane))
        #expect(clampedAnchor.view === rightPane)
        #expect(clampedAnchor.rect == NSRect(x: 0, y: 350, width: 1, height: 1))
        let clampedInWindow = clampedAnchor.view.convert(clampedAnchor.rect, to: nil)
        #expect(rightPane.frame.contains(clampedInWindow))
        #expect(!leftPane.frame.intersects(clampedInWindow))
    }

    @Test func detachedViewsProduceNoAnchor() {
        let detached = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        #expect(SharingPickerAnchor.forContextMenuClick(atTopLeft: CGPoint(x: 20, y: 20), in: detached) == nil)
        #expect(SharingPickerAnchor.forControl(detached, fallbackPane: detached) == nil)
        #expect(SharingPickerAnchor.forScreenPoint(NSPoint(x: 20, y: 20), in: detached) == nil)
        #expect(SharingPickerAnchor.forRect(NSRect(x: 10, y: 10, width: 20, height: 20), in: detached) == nil)
    }
}
