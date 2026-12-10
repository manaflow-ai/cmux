import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Symmetric 80 ms entry and exit opacity fades for both hover background fills
/// and hover buttons across horizontal tabs, bottom screen bars, and sidebar
/// workspace rows (including button hover fills), snapping under Reduce Motion.
@MainActor @Suite(.serialized, .closesItsWindows) struct HoverFadeParityTests {
    private static func makeStrip(isPaneTabRow: Bool) -> (TabStripView, NSWindow) {
        let model = TabStripModel(
            tabs: [
                TabItem(id: TabID("tab0"), title: "First"),
                { var item = TabItem(id: TabID("tab1"), title: "Second"); item.audio = .playing; return item }(),
            ],
            selectedID: TabID("tab0")
        )
        let strip = TabStripView(model: model, isPaneTabRow: isPaneTabRow)
        strip.frame = CGRect(x: 0, y: 0, width: 600, height: Metrics.tabStripHeight)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 80), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = strip
        strip.sync(fromModel: true, animating: false)
        strip.layoutSubtreeIfNeeded()
        return (strip, window)
    }

    @Test func hoverTokensAreSymmetricAtQuickScale() {
        #expect(MotionTunables.fadeDefaults[.hover]?.0 == MotionScale.quick)
        #expect(MotionTunables.fadeDefaults[.hoverOut]?.0 == MotionScale.quick)
    }

    @Test(arguments: [true, false])
    func tabAndScreenHoverFadesBackgroundAndButtonsSymmetrically(_ isPaneTabRow: Bool) throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let kind = isPaneTabRow ? "horizontal tabs" : "screen bar"
        let (strip, window) = Self.makeStrip(isPaneTabRow: isPaneTabRow)
        defer { window.close() }
        let cell = try #require(strip.cells[TabID("tab1")])
        let expectedIn = Motion.tabs.duration(.hover)
        let expectedOut = Motion.tabs.duration(.hoverOut)
        try #require(expectedIn > 0 && expectedIn == expectedOut)

        // Hover entry: tab bg + close button fade in symmetrically.
        cell.isHovered = true
        let bgIn = try #require(cell.backgroundLayer.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                "\(kind): tab bg should fade in on hover")
        #expect(abs(bgIn.duration - expectedIn) < 1e-6)
        let closeBg = try #require(cell.closeBackgroundLayer)
        let closeGlyph = try #require(cell.closeGlyphLayer)
        for (part, layer) in [("close bg", closeBg), ("close glyph", closeGlyph)] {
            let fade = try #require(layer.animation(forKey: "opacity") as? CABasicAnimation, "\(kind): \(part) should fade in")
            #expect(abs(fade.duration - expectedIn) < 1e-6)
            #expect((fade.fromValue as? NSNumber)?.floatValue == 0)
            #expect((fade.toValue as? NSNumber)?.floatValue == 1)
        }

        // Close button hover fill: symmetric fade in and out; press snaps.
        cell.isCloseHovered = true
        let closeFillIn = try #require(closeBg.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                       "\(kind): close hover fill should fade in")
        #expect(abs(closeFillIn.duration - expectedIn) < 1e-6)
        cell.isCloseHovered = false
        let closeFillOut = try #require(closeBg.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                        "\(kind): close hover fill should fade out")
        #expect(abs(closeFillOut.duration - expectedOut) < 1e-6)

        // Audio button hover fill: symmetric fade in and out.
        cell.isAudioHovered = true
        let audioBg = try #require(cell.audioBackgroundLayer)
        let audioFillIn = try #require(audioBg.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                       "\(kind): audio hover fill should fade in")
        #expect(abs(audioFillIn.duration - expectedIn) < 1e-6)
        cell.isAudioHovered = false
        let audioFillOut = try #require(audioBg.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                        "\(kind): audio hover fill should fade out")
        #expect(abs(audioFillOut.duration - expectedOut) < 1e-6)

        // Hover exit: tab bg + close button fade out symmetrically, and hit rect clears immediately.
        cell.isHovered = false
        #expect(cell.closeButtonRect == nil, "\(kind): fading-out close button must not take clicks")
        let bgOut = try #require(cell.backgroundLayer.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                 "\(kind): tab bg should fade out on hover exit")
        #expect(abs(bgOut.duration - expectedOut) < 1e-6)
        for (part, layer) in [("close bg", closeBg), ("close glyph", closeGlyph)] {
            let fade = try #require(layer.animation(forKey: "opacity") as? CABasicAnimation, "\(kind): \(part) should fade out")
            #expect(abs(fade.duration - expectedOut) < 1e-6)
            #expect((fade.toValue as? NSNumber)?.floatValue == 0)
        }

        // Mid-exit re-hover: close button reverses cleanly back to opacity 1.
        cell.isHovered = true
        #expect(cell.closeButtonRect != nil)
        #expect(cell.closeBackgroundLayer?.opacity == 1 && cell.closeGlyphLayer?.opacity == 1)
        let reenter = try #require(cell.closeGlyphLayer?.animation(forKey: "opacity") as? CABasicAnimation,
                                   "\(kind): re-entering mid-exit should fade close glyph back in")
        #expect(abs(reenter.duration - expectedIn) < 1e-6)
        #expect((reenter.toValue as? NSNumber)?.floatValue == 1)
    }

    @Test func reduceMotionMakesTabAndWorkspaceRowHoverInstant() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        let (strip, tabWindow) = Self.makeStrip(isPaneTabRow: true)
        defer { tabWindow.close() }
        let cell = try #require(strip.cells[TabID("tab1")])
        cell.isHovered = true
        #expect(cell.backgroundLayer.animation(forKey: "backgroundColor") == nil)
        #expect(cell.closeGlyphLayer?.animation(forKey: "opacity") == nil)
        cell.isHovered = false
        #expect(cell.backgroundLayer.animation(forKey: "backgroundColor") == nil)
        #expect(cell.closeBackgroundLayer == nil && cell.closeGlyphLayer == nil,
                "Reduce Motion removes close layers immediately on hover exit")

        let workspaces = [
            SidebarWorkspace(id: WorkspaceID("ws-1"), title: "Workspace 1", unread: .count(3)),
        ]
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: workspaces.map { .workspace($0) })],
                                 activeWorkspaceID: nil)
        let list = SidebarListView(model: model)
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 300)
        let rowWindow = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 300), styleMask: [.borderless],
                                 backing: .buffered, defer: false)
        rowWindow.isReleasedWhenClosed = false
        rowWindow.contentView = list
        defer { rowWindow.close() }
        list.reload(animated: false)
        let row = try #require(list.rowViews[.workspace(workspaces[0].id)] as? WorkspaceRowView)

        row.isHovered = true
        row.layoutSubtreeIfNeeded()
        row.updateLayer()
        #expect(row.layer?.animation(forKey: "backgroundColor") == nil)
        #expect(row.closeButton.layer?.animation(forKey: "opacity") == nil)

        row.isHovered = false
        row.layoutSubtreeIfNeeded()
        row.updateLayer()
        #expect(row.layer?.animation(forKey: "backgroundColor") == nil)
        #expect(row.closeButton.layer?.animation(forKey: "opacity") == nil)
    }

    @Test func workspaceRowWithUnreadBadgeFadesButtonsSymmetrically() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }

        let workspaces = [
            SidebarWorkspace(id: WorkspaceID("ws-unread"), title: "Unread Workspace", unread: .count(2)),
        ]
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: workspaces.map { .workspace($0) })],
                                 activeWorkspaceID: nil)
        let list = SidebarListView(model: model)
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 300)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        list.reload(animated: false)
        let row = try #require(list.rowViews[.workspace(workspaces[0].id)] as? WorkspaceRowView)
        row.onMore = {}
        row.layoutSubtreeIfNeeded()

        let expectedIn = Motion.sidebar.duration(.hover)
        let expectedOut = Motion.sidebar.duration(.hoverOut)
        try #require(expectedIn > 0 && expectedIn == expectedOut)

        row.isHovered = true
        row.layoutSubtreeIfNeeded()
        row.updateLayer()
        let bgIn = try #require(row.layer?.animation(forKey: "backgroundColor") as? CABasicAnimation)
        #expect(abs(bgIn.duration - Motion.feedback.duration(.hover)) < 1e-6)
        let closeIn = try #require(row.closeButton.layer?.animation(forKey: "opacity") as? CABasicAnimation)
        #expect(abs(closeIn.duration - expectedIn) < 1e-6)

        row.isHovered = false
        row.layoutSubtreeIfNeeded()
        row.updateLayer()
        let bgOut = try #require(row.layer?.animation(forKey: "backgroundColor") as? CABasicAnimation)
        #expect(abs(bgOut.duration - Motion.feedback.duration(.hoverOut)) < 1e-6)
        let closeOut = try #require(row.closeButton.layer?.animation(forKey: "opacity") as? CABasicAnimation)
        #expect(abs(closeOut.duration - expectedOut) < 1e-6)
    }

    @Test func sidebarRowCloseButtonHoverFillSurvivesUpdateLayer() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }

        let workspaces = [
            SidebarWorkspace(id: WorkspaceID("ws-btn"), title: "Workspace Button"),
        ]
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: workspaces.map { .workspace($0) })],
                                 activeWorkspaceID: nil)
        let list = SidebarListView(model: model)
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 300)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        list.reload(animated: false)
        let row = try #require(list.rowViews[.workspace(workspaces[0].id)] as? WorkspaceRowView)
        row.isHovered = true
        row.layoutSubtreeIfNeeded()
        let button = row.closeButton

        let expectedIn = Motion.feedback.duration(.hover)
        let expectedOut = Motion.feedback.duration(.hoverOut)
        try #require(expectedIn > 0 && expectedIn == expectedOut)

        button.hover.state.hovering = true
        button.updateLayer()
        let fillIn = try #require(button.layer?.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                  "button hover fill fade-in must survive updateLayer()")
        #expect(abs(fillIn.duration - expectedIn) < 1e-6)

        button.hover.state.hovering = false
        button.updateLayer()
        let fillOut = try #require(button.layer?.animation(forKey: "backgroundColor") as? CABasicAnimation,
                                   "button hover fill fade-out must survive updateLayer()")
        #expect(abs(fillOut.duration - expectedOut) < 1e-6)
    }
}
