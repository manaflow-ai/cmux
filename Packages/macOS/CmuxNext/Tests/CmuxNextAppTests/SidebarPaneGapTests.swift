import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextDesignTestSupport
import Testing

/// The curved card leaves a small, unbroken strip of sidebar surface after a row. The resize line
/// stays in the titlebar band, while the flat style keeps its original edge-to-edge geometry.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct SidebarPaneGapTests {
    private func root(style: ChromeStyle) -> (NSWindow, WindowRootView) {
        _ = NSApplication.shared
        let design = DesignSettings.shared
        design.chromeStyle = style
        let model = SidebarModel()
        let root = WindowRootView(sidebar: SidebarContainerView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = root
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        return (window, root)
    }

    @Test func curvedCardUsesTheNamedRowToCardGapAndKeepsTheBandPlain() throws {
        let design = DesignSettings.shared
        let before = design.chromeStyle
        defer { design.chromeStyle = before }
        let (window, root) = root(style: .card)
        defer { window.close() }

        let sidebar = root.sidebar
        let rowEnd = sidebar.frame.maxX + sidebar.paneReach - SidebarStyle.rowEdgeGap
        #expect(root.contentHost.frame.minX - rowEnd == SidebarStyle.rowToPaneGap)
        #expect(sidebar.paneReach > 0)
        let reachPoint = NSPoint(x: sidebar.bounds.maxX + sidebar.paneReach / 2, y: root.contentHost.frame.midY)
        #expect(sidebar.hitTest(sidebar.convert(reachPoint, to: root)) != nil)
        let line = sidebar.handle.convert(sidebar.handleFrameForTesting(), to: root)
        #expect(line.minY >= root.contentHost.frame.maxY - 0.01)
    }

    @Test func flatStyleKeepsTheSidebarAtTheCardEdgeAndItsFullHeightLine() throws {
        let design = DesignSettings.shared
        let before = design.chromeStyle
        defer { design.chromeStyle = before }
        let (window, root) = root(style: .flatSidebarLine)
        defer { window.close() }

        #expect(root.sidebar.paneReach == 0)
        #expect(root.contentHost.frame.minX == root.sidebar.frame.maxX)
        #expect(root.sidebar.handleFrameForTesting().minY == 0)
    }

    /// Two-Tone shades the chrome around the card, and its card edge alone barely reads (a 0.02 shade in light
    /// themes), so the sidebar's line runs the window's full height beside the card, as in the flat styles (Leo
    /// 2026-11-12: "in two-tone mode, it, like, the one between the sidebar and the transcript disappears").
    @Test func twoToneDrawsTheSidebarLineBesideTheCard() throws {
        let design = DesignSettings.shared
        let before = (design.chromeStyle, design.sidebarSurface)
        defer { design.chromeStyle = before.0; design.sidebarSurface = before.1 }
        design.sidebarSurface = .separate
        let (window, root) = root(style: .twoTone)
        defer { window.close() }

        #expect(root.sidebar.paneReach > 0, "Two-Tone is a curved card")
        let line = root.sidebar.handleLineFrameInRoot()
        #expect(line.minY <= root.contentHost.frame.minY + 0.01, "the line stops above the card: \(line), card \(root.contentHost.frame)")
        #expect(line.maxY >= root.contentHost.frame.maxY - 0.01)
    }

    @Test func rightSidebarHitTestsUseSuperviewCoordinatesAndRespectVisibility() throws {
        let design = DesignSettings.shared
        let before = design.chromeStyle
        defer { design.chromeStyle = before }
        let (window, root) = root(style: .card)
        defer { window.close() }
        root.sidebarSide = .right
        root.layoutSubtreeIfNeeded()

        let sidebar = root.sidebar
        #expect(sidebar.frame.minX > sidebar.bounds.width)
        let panePoint = NSPoint(x: 100, y: 100)
        #expect(sidebar.hitTest(panePoint) == nil)
        let inside = NSPoint(x: sidebar.bounds.midX, y: sidebar.bounds.midY)
        #expect(sidebar.hitTest(sidebar.convert(inside, to: root)) != nil)

        // A real child in the extended band catches double conversion of child coordinates.
        let reach = sidebar.visualPaneReach
        #expect(reach > 0)
        let target = NSView(frame: NSRect(x: -reach, y: 100, width: reach, height: 20))
        sidebar.addSubview(target)
        let point = sidebar.convert(NSPoint(x: -reach / 2, y: 110), to: root)
        #expect(sidebar.hitTest(point) === target)
        sidebar.isHidden = true
        #expect(sidebar.hitTest(point) == nil)
    }

    @Test func rootRoutesOnlyUnclaimedReachPointsAndOccludesTheVisibleSurface() throws {
        let design = DesignSettings.shared
        let before = design.chromeStyle
        defer { design.chromeStyle = before }
        let (window, root) = root(style: .card)
        defer { window.close() }

        let sidebar = root.sidebar
        let reach = sidebar.visualPaneReach
        #expect(reach > 0)
        let frame = sidebar.convert(sidebar.bounds, to: root)
        #expect(sidebar.visualFrame(in: root) == CGRect(x: frame.minX, y: frame.minY, width: frame.width + reach, height: frame.height))
        #expect(sidebar.occluderRectInWindow == sidebar.visualFrame(in: nil))

        let band = NSPoint(x: frame.maxX + reach / 2, y: frame.midY)
        let routed = try #require(sidebar.routePaneReach(root, at: band, in: root))
        #expect(routed !== root)
        #expect(routed === sidebar || routed.isDescendant(of: sidebar))
        // A sibling's hit keeps its z-order; a point inside the frame or past the band stays the root's.
        let sibling = NSView()
        #expect(sidebar.routePaneReach(sibling, at: band, in: root) === sibling)
        #expect(sidebar.routePaneReach(root, at: NSPoint(x: frame.midX, y: frame.midY), in: root) === root)
        #expect(sidebar.routePaneReach(root, at: NSPoint(x: frame.maxX + reach + 1, y: frame.midY), in: root) === root)

        root.sidebarSide = .right
        root.layoutSubtreeIfNeeded()
        let right = sidebar.convert(sidebar.bounds, to: root)
        #expect(sidebar.visualFrame(in: root).minX == right.minX - sidebar.visualPaneReach)
        #expect(sidebar.visualFrame(in: root).maxX == right.maxX)

        sidebar.isHidden = true
        #expect(sidebar.occluderRectInWindow == nil)
        #expect(sidebar.routePaneReach(root, at: band, in: root) === root)
    }

    @Test func styleSwitchRemountsTheDividerAtTheNewSurfaceEdge() throws {
        let design = DesignSettings.shared
        let before = design.chromeStyle
        defer { design.chromeStyle = before }
        let (window, root) = root(style: .card)
        defer { window.close() }

        let cardLineX = root.sidebar.handleLineFrameInRoot().midX
        let cardReach = root.sidebar.paneReach
        #expect(cardReach > 0)

        design.chromeStyle = .flatSidebarLine
        root.applyMainPane()
        root.sidebar.apply()
        root.layoutSubtreeIfNeeded()

        let flatLineX = root.sidebar.handleLineFrameInRoot().midX
        #expect(cardLineX - flatLineX == cardReach)
        #expect(flatLineX == root.sidebar.frame.maxX)
    }
}

private extension SidebarContainerView {
    func handleFrameForTesting() -> CGRect {
        handle.drawnLineFrame
    }

    func handleLineFrameInRoot() -> CGRect {
        handle.convert(handleFrameForTesting(), to: superview)
    }
}
