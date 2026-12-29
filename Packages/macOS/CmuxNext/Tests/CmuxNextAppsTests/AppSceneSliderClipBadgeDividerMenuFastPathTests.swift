import AppKit
import CmuxNextDesign
@testable import CmuxNextApps
import Testing

@MainActor
@Suite struct AppSceneSliderClipBadgeDividerMenuFastPathTests {
    @Test func sliderCachesHeightAndTrackFillAcrossSteadyStatePasses() {
        _ = NSApplication.shared
        let node = AppSceneNode(
            type: .slider,
            props: [
                "min": .number(0),
                "max": .number(100),
                "value": .number(40),
                "onChange": .bool(true),
            ]
        )
        let view = AppSceneSliderNSView(id: "slider-1", node: node)
        view.appearance = NSAppearance(named: .aqua)
        view.configure(node)

        let firstHeight = view.contentHeight(width: 200)
        #expect(firstHeight > 0)
        let cached = view.cachedSliderHeight
        #expect(cached?.height == firstHeight)
        #expect(cached?.key.controlSize == .regular)

        view.layoutContent(in: CGRect(x: 0, y: 0, width: 200, height: firstHeight))
        #expect(view.cachedSliderHeight?.key == cached?.key)
        #expect(view.cachedSliderHeight?.height == firstHeight)

        view.paint()
        let aquaColor = view.appliedTrackFillColor
        #expect(aquaColor != nil)

        // Repeat configure + paint in steady state keeps cached color and height.
        view.configure(node)
        view.paint()
        #expect(view.appliedTrackFillColor == aquaColor)
        #expect(view.contentHeight(width: 200) == firstHeight)

        // Appearance switch refreshes track fill color.
        view.appearance = NSAppearance(named: .darkAqua)
        view.paint()
        #expect(view.appliedTrackFillColor != nil)
        #expect(view.appliedTrackFillColor != aquaColor)
    }

    @Test func clipGuardsSteadyStateLayerWritesAndUpdatesOnRadiusChange() {
        _ = NSApplication.shared
        let clippedPanel = AppSceneNode(type: .panel, props: ["clipped": .bool(true), "cornerRadius": .number(8)])
        let panel = AppScenePanelNSView(id: "clip-panel", node: clippedPanel)
        panel.configure(clippedPanel)
        #expect(panel.childHost.layer?.masksToBounds == true)
        #expect(panel.childHost.layer?.cornerCurve == .continuous)
        #expect(panel.childHost.layer?.cornerRadius == 8)

        // Repeat steady-state configure keeps clipped state intact.
        panel.configure(clippedPanel)
        #expect(panel.childHost.layer?.masksToBounds == true)
        #expect(panel.childHost.layer?.cornerRadius == 8)

        // Disabling clipped unclips cleanly.
        let unclippedPanel = AppSceneNode(type: .panel, props: ["clipped": .bool(false), "cornerRadius": .number(8)])
        panel.configure(unclippedPanel)
        #expect(panel.childHost.layer?.masksToBounds == false)
        #expect(panel.childHost.layer?.cornerRadius == 0)

        // Self-hosted node uses AppSceneClipView and preserves instance across steady-state configures.
        let clippedNode = AppSceneNode(type: .vStack, props: ["clipped": .bool(true), "cornerRadius": .number(6)])
        let nodeView = AppSceneNodeNSView(id: "clip-node", node: clippedNode)
        nodeView.configure(clippedNode)
        let firstClip = nodeView.clipView
        #expect(firstClip != nil)
        #expect(firstClip?.layer?.cornerRadius == 6)

        nodeView.configure(clippedNode)
        #expect(nodeView.clipView === firstClip)
        #expect(nodeView.clipView?.layer?.cornerRadius == 6)

        let unclippedNode = AppSceneNode(type: .vStack, props: ["clipped": .bool(false)])
        nodeView.configure(unclippedNode)
        #expect(nodeView.clipView == nil)
    }

    @Test func badgeLayoutGuardsRedundantFrameWrites() {
        _ = NSApplication.shared
        let node = AppSceneNode(type: .badge, props: ["text": .string("12"), "tone": .string("accent")])
        let view = AppSceneBadgeNSView(id: "badge-1", node: node)
        view.configure(node)
        let rect = CGRect(x: 0, y: 0, width: 120, height: 24)
        view.layoutContent(in: rect)
        let firstFrame = view.subviews.first?.frame
        #expect(firstFrame != nil)
        #expect((firstFrame?.width ?? 0) > 0)

        view.layoutContent(in: rect)
        #expect(view.subviews.first?.frame == firstFrame)
    }

    @Test func dividerCachesSeparatorColorAndRefreshesOnAppearanceFlip() {
        _ = NSApplication.shared
        let node = AppSceneNode(type: .divider)
        let view = AppSceneDividerNSView(id: "div-1", node: node)
        view.appearance = NSAppearance(named: .aqua)
        view.configure(node)
        let rect = CGRect(x: 0, y: 0, width: 200, height: 0.5)
        view.layoutContent(in: rect)
        #expect(view.lineLayer.frame == rect)

        // Drive updateLayer() (which runs paintDecorations() then paint()) to ensure the
        // divider owns its lineLayer backgroundColor without thrashing against decorations.
        view.updateLayer()
        let aquaColor = view.appliedSeparatorColor
        #expect(aquaColor != nil)
        #expect(view.lineLayer.backgroundColor == aquaColor)
        #expect(view.layer?.backgroundColor == nil)

        // Repeated updateLayer() calls keep lineLayer.backgroundColor and cache intact.
        view.updateLayer()
        #expect(view.appliedSeparatorColor == aquaColor)
        #expect(view.lineLayer.backgroundColor == aquaColor)

        view.appearance = NSAppearance(named: .darkAqua)
        view.updateLayer()
        #expect(view.appliedSeparatorColor != nil)
        #expect(view.appliedSeparatorColor != aquaColor)
        #expect(view.lineLayer.backgroundColor == view.appliedSeparatorColor)
    }

    @Test func menuCachesAccessibilityInkAndHoverFillAcrossSteadyState() {
        _ = NSApplication.shared
        let node = AppSceneNode(type: .menu, props: ["title": .string("Actions")])
        let view = AppSceneMenuNSView(id: "menu-1", node: node)
        view.appearance = NSAppearance(named: .aqua)
        view.configure(node)
        #expect(view.appliedAccessibilityLabel == "Actions")

        view.paint()
        let aquaInk = view.appliedInkColor
        let firstFill = view.appliedFillPaintState
        #expect(aquaInk != nil)
        #expect(firstFill?.hovered == false)

        // Repeat configure + paint in steady state keeps cached state.
        view.configure(node)
        view.paint()
        #expect(view.appliedAccessibilityLabel == "Actions")
        #expect(view.appliedInkColor == aquaInk)
        #expect(view.appliedFillPaintState == firstFill)

        // Title change updates accessibility cache; appearance change updates ink.
        let renamed = AppSceneNode(type: .menu, props: ["title": .string("More")])
        view.configure(renamed)
        #expect(view.appliedAccessibilityLabel == "More")

        view.appearance = NSAppearance(named: .darkAqua)
        view.paint()
        #expect(view.appliedInkColor != nil)
        #expect(view.appliedInkColor != aquaInk)
    }
}
