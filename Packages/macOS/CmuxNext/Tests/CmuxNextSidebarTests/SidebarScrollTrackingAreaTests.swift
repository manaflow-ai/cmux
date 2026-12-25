import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A scroll tick makes no tracking area again. The clip's move dirties the tracking areas of every view under it, so
/// AppKit calls `updateTrackingAreas` on the list and on every row's views each tick; removing and recreating an
/// `.inVisibleRect` area every time causes redundant tracking-rect invalidations and re-emits entered events under
/// a still pointer.
@MainActor @Suite struct SidebarScrollTrackingAreaTests {
    @Test func theListKeepsItsOneTrackingAreaAcrossUpdates() throws {
        let h = SidebarRowGeometryTests.make(60)
        defer { h.window.close() }
        h.list.updateTrackingAreas()
        let area = try #require(h.list.trackingAreas.first)
        #expect(h.list.trackingAreas.count == 1)
        #expect(area.options.contains([.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect]))
        for _ in 0..<5 { h.list.updateTrackingAreas() }
        #expect(h.list.trackingAreas.count == 1 && h.list.trackingAreas.first === area, "an update made the list's tracking area again")
        // An area someone else put on the list goes at the next update, as before; the list's own stays.
        h.list.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: h.list))
        h.list.updateTrackingAreas()
        #expect(h.list.trackingAreas.count == 1 && h.list.trackingAreas.first === area)
        // Taken away, it is made again.
        h.list.removeTrackingArea(area)
        h.list.updateTrackingAreas()
        #expect(h.list.trackingAreas.count == 1 && h.list.trackingAreas.first !== area)
    }

    @Test func aPullRequestBadgeKeepsItsOneTrackingAreaAcrossUpdates() throws {
        let badge = SidebarPullRequestBadgeView(frame: NSRect(x: 0, y: 0, width: 40, height: 16))
        badge.updateTrackingAreas()
        let area = try #require(badge.trackingAreas.first)
        for _ in 0..<5 { badge.updateTrackingAreas() }
        #expect(badge.trackingAreas.count == 1 && badge.trackingAreas.first === area, "an update made the badge's tracking area again")
    }

    @Test func keepVisibleRectTrackingAreaReusesReplacesOnOptionChangeAndRecoversOnRemoval() throws {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        let foreignOwner = NSObject()
        let foreign = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: foreignOwner)
        view.addTrackingArea(foreign)

        var slot: NSTrackingArea?
        let first = view.keepVisibleRectTrackingArea(&slot, options: [.mouseEnteredAndExited, .activeAlways])
        #expect(first.options == [.mouseEnteredAndExited, .activeAlways, .inVisibleRect])
        #expect(first.owner === view)
        #expect(slot === first)

        // Repeated calls and bounds changes keep the exact same `.inVisibleRect` tracking area and preserve foreign areas.
        for width in [140, 180, 220, 260] {
            view.frame = NSRect(x: 0, y: 0, width: width, height: 28)
            let kept = view.keepVisibleRectTrackingArea(&slot, options: [.mouseEnteredAndExited, .activeAlways])
            #expect(kept === first)
        }
        #expect(view.trackingAreas.contains { $0 === foreign })
        #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)

        // Changing options replaces the area cleanly.
        let updated = view.keepVisibleRectTrackingArea(&slot, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways])
        #expect(updated !== first)
        #expect(updated.options == [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect])
        #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)

        // External removal is recovered on the next update.
        view.removeTrackingArea(updated)
        let recovered = view.keepVisibleRectTrackingArea(&slot, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways])
        #expect(recovered !== updated)
        #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)
        #expect(view.trackingAreas.contains { $0 === foreign })
    }

    @Test func chromeHoverKeepsItsTrackingAreaAcrossUpdates() throws {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        let hover = ChromeHover(view)
        hover.updateTrackingAreas()
        let owned = view.trackingAreas.filter { $0.owner === view }
        let area = try #require(owned.first)
        #expect(owned.count == 1)
        #expect(area.options.contains(.inVisibleRect))
        for _ in 0..<6 { hover.updateTrackingAreas() }
        let after = view.trackingAreas.filter { $0.owner === view }
        #expect(after.count == 1 && after.first === area)
        view.removeTrackingArea(area)
        hover.updateTrackingAreas()
        let recreated = view.trackingAreas.filter { $0.owner === view }
        #expect(recreated.count == 1 && recreated.first !== area)
    }

    @Test func sidebarChromeAndHoverCardViewsKeepTheirVisibleRectTrackingAreas() throws {
        let views: [NSView] = [
            SidebarCardTextButton(frame: NSRect(x: 0, y: 0, width: 64, height: 22)),
            SidebarNowPlayingCardView(frame: NSRect(x: 0, y: 0, width: 220, height: 64)),
            SidebarRailView(),
            SidebarUpdateButton(frame: NSRect(x: 0, y: 0, width: 160, height: 24)),
            SidebarUpdateCardView(frame: NSRect(x: 0, y: 0, width: 220, height: 72)),
            SpaceComposerRow(frame: NSRect(x: 0, y: 0, width: 200, height: 34)),
            SpaceComposerButton(style: .primary, title: "Create"),
            WorkspaceHoverCardDisclosure(),
            WorkspaceHoverCardPortRow(),
            WorkspaceTabHoverCardRow(style: .standard),
        ]
        for view in views {
            view.frame = NSRect(x: 0, y: 0, width: 200, height: 32)
            view.updateTrackingAreas()
            let initial = view.trackingAreas.filter { $0.owner === view }
            let area = try #require(initial.first, "\(type(of: view)) registered no owned tracking area")
            #expect(initial.count == 1, "\(type(of: view)) registered \(initial.count) owned tracking areas")
            #expect(area.options.contains(.inVisibleRect), "\(type(of: view)) tracking area missing .inVisibleRect")
            for step in 1...5 {
                view.frame = NSRect(x: 0, y: 0, width: 200 + CGFloat(step * 4), height: 32)
                view.updateTrackingAreas()
            }
            let after = view.trackingAreas.filter { $0.owner === view }
            #expect(after.count == 1 && after.first === area, "\(type(of: view)) churned its .inVisibleRect tracking area across updates")
            view.removeTrackingArea(area)
            view.updateTrackingAreas()
            let recreated = view.trackingAreas.filter { $0.owner === view }
            #expect(recreated.count == 1 && recreated.first !== area, "\(type(of: view)) failed to recover after external tracking area removal")
        }
    }

    @Test func profileBarKeepsItsVisibleRectTrackingAreaAndPreservesForeignAreas() throws {
        let model = SidebarModel()
        model.profiles = [SidebarProfile(id: ProfileKey("p1"), name: "Space", color: .blue)]
        let bar = ProfileBarView(model: model)
        bar.frame = NSRect(x: 0, y: 0, width: 220, height: 28)
        let foreignOwner = NSObject()
        let foreign = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: foreignOwner)
        bar.addTrackingArea(foreign)

        bar.updateTrackingAreas()
        let area = try #require(bar.trackingAreas.first { $0.owner === bar })
        #expect(area.options == [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect])
        for step in 1...5 {
            bar.frame = NSRect(x: 0, y: 0, width: 220 + CGFloat(step * 4), height: 28)
            bar.updateTrackingAreas()
        }
        let after = bar.trackingAreas.filter { $0.owner === bar }
        #expect(after.count == 1 && after.first === area)
        #expect(bar.trackingAreas.contains { $0 === foreign })

        bar.removeTrackingArea(area)
        bar.updateTrackingAreas()
        let recreated = bar.trackingAreas.filter { $0.owner === bar }
        #expect(recreated.count == 1 && recreated.first !== area)
    }
}
