import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// With the address field in the tab row (`OmnibarPlacement.compact`), the toolbar band's Back and Forward show with
/// the sidebar alone, as its + does: open, or floating over the content. Over a hidden sidebar the corner's hover opens
/// the band to the sidebar toggle alone, so no arrows stand beside the field (2026-12-05: "hide the buttons here when
/// the sidebar is collapsed and only show it on the sidebar toggle/peek"). With the field in its own row the band
/// opens whole, as it did.
@MainActor @Suite(.closesItsWindows, .serialized) struct CompactBandTrailTests {
    /// A window root in a titled, full-size-content window, sidebar hidden at 260 pt.
    private func hiddenRoot() -> (NSWindow, WindowRootView) {
        _ = NSApplication.shared
        let model = SidebarModel()
        model.width = 260
        model.presentation = .hidden
        let root = WindowRootView(sidebar: SidebarContainerView(model: model), revealClock: ManualClock())
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = root
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        root.sidebar.restore(width: 260, presentation: .hidden)
        root.sidebarHidden = true
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        return (window, root)
    }

    /// Runs `body` with the placement, motion reduced so slides land in the turn that starts them, then puts the
    /// shared settings back.
    private func with(_ placement: OmnibarPlacement, _ body: () throws -> Void) rethrows {
        let design = DesignSettings.shared
        let saved = (design.browserAddressBarLayout, Motion.reduceMotionOverride)
        defer { (design.browserAddressBarLayout, Motion.reduceMotionOverride) = saved }
        (design.browserAddressBarLayout, Motion.reduceMotionOverride) = (placement, true)
        try body()
    }

    /// The pointer over the top-left corner opens the band, laid out.
    private func hoverCorner(_ root: WindowRootView) {
        root.titlebarReveal.setPointerInside(true)
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
    }

    @Test func theCornersHoverOpensTheBandToTheToggleAlone() throws {
        try with(.compact) {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            let band = root.toolbarBand
            #expect(band.frame.width == 0)
            hoverCorner(root)
            band.layoutSubtreeIfNeeded()
            #expect(root.collapsedBand.isOpen)
            #expect(band.presence == 1, "\(root.collapsedBand.widths)")
            #expect(band.trail.presence == 0)
            let toggle = try #require(band.slots().frames.first)
            #expect(abs(band.frame.width - (toggle.x + toggle.width)) < 1, "the band is as wide as the toggle's slot")
            #expect(abs((root.toolbarBandReserve?.width ?? 0) - (toggle.x + toggle.width)) < 1, "and the Home page's top row keeps clear of no more")
            #expect(band.sidebarToggle.frame.width == toggle.width)
            #expect(band.trail.isHidden, "Back and Forward are out of the key loop too")
            #expect(band.backButton.frame.width == 0 && band.forwardButton.frame.width == 0)
        }
    }

    @Test func aFloatingSidebarShowsBackAndForward() throws {
        try with(.compact) {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            let band = root.toolbarBand
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.needsLayout = true
            root.layoutSubtreeIfNeeded()
            band.layoutSubtreeIfNeeded()
            #expect(band.presence == 1)
            #expect(band.trail.presence == 1)
            #expect(!band.trail.isHidden && band.trail.alphaValue == 1)
            let slots = band.slots()
            #expect(abs(band.frame.width - slots.width) < 1)
            #expect(band.backButton.frame.width == slots.frames[1].width && band.forwardButton.frame.width == slots.frames[2].width)
        }
    }

    @Test func aShownSidebarShowsBackAndForward() throws {
        try with(.compact) {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            let band = root.toolbarBand
            hoverCorner(root)
            // Toggle Sidebar, the pointer still on the toggle.
            root.sidebar.model.toggle()
            root.sidebar.apply()
            root.sidebarHidden = false
            root.needsLayout = true
            root.layoutSubtreeIfNeeded()
            band.layoutSubtreeIfNeeded()
            #expect(band.presence == 1)
            #expect(band.trail.presence == 1)
            #expect(!band.trail.isHidden && band.trail.alphaValue == 1)
            #expect(band.backButton.frame == band.slots().frames(presence: 1, height: band.bounds.height)[1])
            #expect(abs((root.toolbarBandReserve?.width ?? 0) - band.slots().width) < 1)
        }
    }

    @Test func aFieldInItsOwnRowKeepsTheWholeBandOnTheCornersHover() throws {
        try with(.separate) {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            let band = root.toolbarBand
            hoverCorner(root)
            band.layoutSubtreeIfNeeded()
            #expect(band.presence == 1, "\(root.collapsedBand.widths)")
            #expect(band.trail.presence == 1)
            #expect(!band.trail.isHidden && band.trail.alphaValue == 1)
            #expect(abs(band.frame.width - band.slots().width) < 1)
            #expect(abs((root.toolbarBandReserve?.width ?? 0) - band.slots().width) < 1, "the Home page's top row keeps clear of the whole band")
        }
    }

    /// The trail lies over the whole band and takes no press of its own: the toggle under it keeps its presses.
    @Test func theTrailTakesNoPressOfItsOwn() throws {
        try with(.separate) {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            let band = root.toolbarBand
            hoverCorner(root)
            band.layoutSubtreeIfNeeded()
            let (toggle, back) = (band.sidebarToggle.frame, band.backButton.frame)
            #expect(band.trail.hitTest(CGPoint(x: back.midX, y: back.midY)) === band.backButton)
            #expect(band.trail.hitTest(CGPoint(x: toggle.midX, y: toggle.midY)) == nil)
            #expect(band.hitTest(root.convert(CGPoint(x: toggle.midX, y: toggle.midY), from: band)) === band.sidebarToggle)
        }
    }
}
