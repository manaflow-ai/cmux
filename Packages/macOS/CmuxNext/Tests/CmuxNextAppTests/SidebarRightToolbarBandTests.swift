import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The toolbar band (sidebar toggle, Back, Forward) sits over the sidebar, on its side (R109). The user, 2026-12-08:
/// "these icons don't move to the right when I change the sidebar to right side". With the sidebar on the right the band
/// sat after the traffic lights, over the content; it now sits at the window's right edge above the sidebar, the
/// toggle outermost, moves live when the side changes, and the traffic lights stay at the left.
@MainActor @Suite(.closesItsWindows, .serialized) struct SidebarRightToolbarBandTests {
    func root(side: SidebarSide, hidden: Bool = false) -> (NSWindow, WindowRootView) {
        _ = NSApplication.shared
        let model = SidebarModel()
        if hidden { model.presentation = .hidden }
        let root = WindowRootView(sidebar: SidebarContainerView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = root
        if hidden {
            root.sidebar.isHidden = true
            root.sidebarHidden = true
        }
        root.sidebarSide = side
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        return (window, root)
    }

    func inRoot(_ view: NSView, _ root: WindowRootView) -> CGRect { root.convert(view.bounds, from: view) }

    @Test func aRightSidebarsBandSitsAtTheWindowsRightEdgeAboveTheSidebar() throws {
        let (window, root) = root(side: .right)
        defer { window.close() }
        let band = root.toolbarBand
        let (toggle, back, forward) = (inRoot(band.sidebarToggle, root), inRoot(band.backButton, root), inRoot(band.forwardButton, root))
        let sidebar = root.sidebar.frame
        let lights = root.convert(try #require(WindowTitlebar.trafficLightsFrame(in: window)), from: nil)
        #expect(band.presence == 1)
        #expect(toggle.width > 0)
        // Above the sidebar, the toggle outermost, Back before Forward.
        #expect(band.frame.minX >= sidebar.minX, "band \(band.frame) is not over the sidebar \(sidebar)")
        #expect(band.frame.maxX <= root.bounds.maxX)
        #expect(root.bounds.maxX - toggle.maxX < lights.minX + 1, "the toggle ends \(root.bounds.maxX - toggle.maxX) pt from the edge")
        #expect(back.maxX <= forward.minX + 0.5 && forward.maxX <= toggle.minX + 0.5)
        // The traffic lights stay at the left, nowhere near the band.
        #expect(lights.maxX < sidebar.minX)
        // The sidebar's titlebar row ends before the band, the + clear of it.
        let plus = root.sidebar.sidebarView.newButton
        #expect(plus.convert(plus.bounds, to: nil).maxX <= band.convert(band.bounds, to: nil).minX - Metrics.space2 + 0.5)
    }

    @Test func changingTheSideMovesTheBandLive() {
        let (window, root) = root(side: .left)
        defer { window.close() }
        let leftBand = root.toolbarBand.frame
        let leftToggle = inRoot(root.toolbarBand.sidebarToggle, root)
        #expect(leftBand.minX < root.bounds.midX)
        root.sidebarSide = .right
        #expect(root.toolbarBand.frame.minX > root.bounds.midX, "the band stayed at \(root.toolbarBand.frame)")
        #expect(inRoot(root.toolbarBand.sidebarToggle, root).maxX > inRoot(root.toolbarBand.forwardButton, root).maxX)
        root.sidebarSide = .left
        // Back where it was, the toggle first again.
        #expect(root.toolbarBand.frame == leftBand)
        #expect(inRoot(root.toolbarBand.sidebarToggle, root) == leftToggle)
        #expect(leftToggle.maxX <= inRoot(root.toolbarBand.backButton, root).minX + 0.5)
    }

    /// Strips under the lights start their tabs after the accessory: over a right sidebar the band is not after the
    /// lights, so it is not part of what they keep clear of.
    @Test func theAccessoryAfterTheLightsLeavesOutARightSidebarsBand() {
        let (window, root) = root(side: .right)
        defer { window.close() }
        let band = root.toolbarBand.convert(root.toolbarBand.bounds, to: nil)
        #expect(!root.titlebarAccessoryFrame.intersects(band))
        #expect(!root.titlebarAccessoryReserve.intersects(band))
        root.sidebarSide = .left
        #expect(root.titlebarAccessoryFrame.contains(root.toolbarBand.convert(root.toolbarBand.bounds, to: nil)))
    }

    /// The + rides the band's leading edge while a right sidebar collapses, never sliding under the band.
    @Test func thePlusNeverSlidesUnderARightSidebarsBandWhileItCollapses() {
        let (window, root) = root(side: .right)
        defer { window.close() }
        let width = root.sidebar.model.width
        let resting = root.sidebar.sidebarView.newButton.convert(root.sidebar.sidebarView.newButton.bounds, to: nil)
        var shownFrames = 0
        for step in stride(from: 20, through: 0, by: -1) {
            root.sidebar.widthConstraint.constant = width * CGFloat(step) / 20
            root.needsLayout = true
            root.layoutSubtreeIfNeeded()
            let band = root.toolbarBand.convert(root.toolbarBand.bounds, to: nil)
            let button = root.sidebar.sidebarView.newButton
            let frame = button.convert(button.bounds, to: nil)
            guard frame.intersection(root.sidebar.convert(root.sidebar.bounds, to: nil)).width > 0.5 else { continue }
            shownFrames += 1
            #expect(frame.maxX <= band.minX - Metrics.space2 + 0.5,
                    "step \(step): the + ending at x \(frame.maxX) is under the band starting at \(band.minX)")
        }
        #expect(shownFrames > 2)
        root.sidebar.widthConstraint.constant = width
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        let button = root.sidebar.sidebarView.newButton
        #expect(abs(button.convert(button.bounds, to: nil).minX - resting.minX) < 0.5)
    }

    /// With a right sidebar hidden, the corner that reveals the band is the window's top-right, around the open
    /// toggle's slot: not the traffic lights, and not Back and Forward.
    @Test func aHiddenRightSidebarsRevealZoneIsTheTopRightCorner() throws {
        let (window, root) = root(side: .right, hidden: true)
        defer { window.close() }
        #expect(root.toolbarBand.frame.width == 0)
        #expect(abs(root.toolbarBand.frame.maxX - root.bounds.maxX) < 1, "the closed band sits at \(root.toolbarBand.frame)")
        let zone = root.titlebarRevealRegion.frame
        let lights = root.convert(try #require(WindowTitlebar.trafficLightsFrame(in: window)), from: nil)
        #expect(zone.maxX == root.bounds.maxX)
        #expect(!zone.contains(CGPoint(x: lights.maxX + 1, y: zone.midY)))
        #expect(!zone.contains(CGPoint(x: root.bounds.midX, y: zone.midY)))
        // The open band's toggle slot is in the zone, Back's and Forward's are not.
        let toggleSlot = try #require(root.toolbarBand.slots().frames.last)
        let openToggleMidX = root.toolbarBandReserve.map { root.convert($0, from: nil).minX + toggleSlot.x + toggleSlot.width / 2 }
        let forwardSlot = root.toolbarBand.slots().frames[root.toolbarBand.slots().frames.count - 2]
        let openForwardMidX = root.toolbarBandReserve.map { root.convert($0, from: nil).minX + forwardSlot.x + forwardSlot.width / 2 }
        #expect(zone.contains(CGPoint(x: try #require(openToggleMidX), y: zone.midY)))
        #expect(!zone.contains(CGPoint(x: try #require(openForwardMidX), y: zone.midY)))
    }

    /// The placement rule alone: mirrored at the right edge, full screen (no lights) included, and closed at its edge.
    @Test func thePlacementMirrorsAtTheRightEdge() {
        let slots = TopRowSpacing.Slots(frames: [.init(x: 0, width: 20), .init(x: 22, width: 20)], width: 42, leadingInk: 4)
        let lights = CGRect(x: 14, y: 690, width: 52, height: 14)
        let open = ToolbarBandPlacement(side: .right, rowWidth: 1000, midY: 697, height: 24, slots: slots, presence: 1, lights: lights, gap: 10)
        #expect(open.full == open.shown)
        #expect(open.full.maxX == 1000 - (lights.minX - slots.leadingInk))
        #expect(open.full.width == 42 && open.full.midY == 697)
        let closed = ToolbarBandPlacement(side: .right, rowWidth: 1000, midY: 697, height: 24, slots: slots, presence: 0, lights: lights, gap: 10)
        #expect(closed.shown.width == 0 && closed.shown.minX == 1000)
        #expect(closed.full == open.full)
        let fullScreen = ToolbarBandPlacement(side: .right, rowWidth: 1000, midY: 697, height: 24, slots: slots, presence: 1, lights: nil, gap: 10)
        #expect(fullScreen.full.maxX == 1000 - Metrics.space3)
        let leftFullScreen = ToolbarBandPlacement(side: .left, rowWidth: 1000, midY: 697, height: 24, slots: slots, presence: 1, lights: nil, gap: 10)
        #expect(leftFullScreen.full.minX == Metrics.space3)
    }

    /// The mirrored slot rule: the mirror image of a left band's glyphs, anchored at the trailing edge, gets the left
    /// band's frames mirrored, in left-to-right order, with the same edge ink inset.
    @Test func trailingSlotsAreTheLeftSlotsMirrored() {
        let glyphs = [TopRowSpacing.Glyph(imageWidth: 20, ink: 3...17), TopRowSpacing.Glyph(imageWidth: 16, ink: 4...12),
                      TopRowSpacing.Glyph(imageWidth: 16, ink: 4...12)]
        let side = TopRowSpacing.buttonSide, gap = TopRowSpacing.glyphGap
        let left = TopRowSpacing.slots(side: side, gap: gap, glyphs: glyphs)
        let right = TopRowSpacing.trailingSlots(side: side, gap: gap, glyphs: Array(glyphs.reversed().map(\.mirrored)))
        #expect(right.width == left.width)
        #expect(right.leadingInk == left.leadingInk)
        let mirrored = left.frames.reversed().map { TopRowSpacing.Slots.Frame(x: left.width - $0.x - $0.width, width: $0.width) }
        #expect(right.frames == Array(mirrored))
    }
}
