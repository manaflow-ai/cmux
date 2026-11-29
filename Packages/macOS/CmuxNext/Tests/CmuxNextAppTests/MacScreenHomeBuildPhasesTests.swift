import AppKit
@testable import CmuxNextMacScreen
import CmuxNextWakeups
import Foundation
import Testing

/// Where the Screen Sharing page's 150-row build spends its time (Leo, 2026-11-29: "i seemed to beachball extremely
/// hard on the scren sharing screen like there were so many hosts"): making the rows, painting them, laying them
/// out and measuring them, then the page's own build and layout, first and again. Prints one `MACSCREEN_PHASE` line.
@MainActor @Suite(.serialized) struct MacScreenHomeBuildPhasesTests {
    typealias P = MacScreenHomeManyHostsPerfTests
    @Test func buildPhases() {
        let w = MacScreenHomeManyHostsPerfTests.Window()
        let home = MacScreenHomeView(host: MacScreenShareHost(work: BackgroundWork()), actions: MacScreenHomeActions())
        w.host(home)
        home.resolveColors()
        let devices = MacScreenHomeManyHostsPerfTests.snapshotDevices()
        var section: NSView?
        let make = P.ms { section = home.yourDevices(.list(devices), look: .offlineLines) }
        let paint = P.ms { if let section { home.paint(section) } }
        let holder = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading)
        holder.frame = NSRect(x: 0, y: 0, width: 620, height: 900)
        w.root.addSubview(holder)
        holder.widthAnchor.constraint(equalToConstant: 620).isActive = true
        let add = P.ms { if let section { MacScreenStack.addFullWidth(section, to: holder) } }
        let layout = P.ms { holder.layoutSubtreeIfNeeded() }
        let fitting = P.ms { _ = holder.fittingSize }
        let relayout = P.ms { holder.needsLayout = true; holder.layoutSubtreeIfNeeded() }
        let remove = P.ms { holder.removeFromSuperview() }
        let snapshot = MacScreenHomeSnapshot(devices: .list(devices), sharingLook: .list, devicesLook: .offlineLines)
        let build1 = P.ms { home.build(snapshot) }
        let page1 = P.ms { home.layoutPage() }
        let bumped = MacScreenHomeSnapshot(devices: .list(MacScreenHomeManyHostsPerfTests.snapshotDevices(bump: 7)),
                                           sharingLook: .list, devicesLook: .offlineLines)
        let build2 = P.ms { home.build(bumped) }
        let page2 = P.ms { home.layoutPage() }
        let views = Self.count(home)
        print("MACSCREEN_PHASE make_ms=\(make) paint_ms=\(paint) add_ms=\(add) layout_ms=\(layout) fitting_ms=\(fitting) " +
              "relayout_ms=\(relayout) remove_ms=\(remove) build1_ms=\(build1) page1_ms=\(page1) build2_ms=\(build2) " +
              "page2_ms=\(page2) views=\(views)")
        #expect(views > 0)
        w.window.close()
    }

    static func count(_ view: NSView) -> Int { 1 + view.subviews.reduce(0) { $0 + count($1) } }
}
