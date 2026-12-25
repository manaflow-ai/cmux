import AppKit
@testable import CmuxNextDevices
@testable import CmuxNextDesign
@testable import CmuxNextMacScreen
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// Field hangs hq#40963 (signatures 7d24674eca, 8817bd340a, 091ebfd102): 8.9-16.6 s on a NIGHTLY,
/// all main-thread own work in `-[NSWindow updateConstraintsIfNeeded]` from the display cycle, down
/// `NSISEngine optimize -> _minimizeConstantInObjectiveRow -> expression_merge`. That is one solve of the whole
/// window's constraint system, so its cost grows with the views and constraints the window holds. The Screen
/// Sharing page built every device row (2414 views for 150 hosts) and the solve held the main thread for
/// seconds. This bounds that system at the cause: the page's views and constraints stay flat as the device list
/// grows, and the window's display-cycle pass after a presence change stays short at fleet size.
@MainActor @Suite(.serialized, .closesItsWindows) struct MacScreenHomeConstraintBoundTests {
    struct Census: CustomStringConvertible {
        var views = 0
        var constraints = 0
        var description: String { "views=\(views) constraints=\(constraints)" }
    }

    static func census(_ view: NSView) -> Census {
        var c = Census(views: 1, constraints: view.constraints.count)
        for sub in view.subviews {
            let s = census(sub)
            c.views += s.views
            c.constraints += s.constraints
        }
        return c
    }

    static func devices(_ n: Int, bump: Int? = nil) -> [MacScreenHomeSnapshot.Device] {
        (0..<n).map { i in
            let access: MacScreenAccess = i == bump ? MacScreenAccess(.view) : (i % 5 == 0 ? MacScreenAccess(.ask) : MacScreenAccess(.full))
            return .init(id: "host-\(i)", name: "lane-\(i)", isPhone: false, online: i % 4 != 0,
                         macScreenShared: i % 3 != 0, access: access, platform: .macos)
        }
    }

    static func snapshot(_ n: Int, bump: Int? = nil) -> MacScreenHomeSnapshot {
        MacScreenHomeSnapshot(devices: .list(devices(n, bump: bump)), sharingLook: .list, devicesLook: .offlineLines)
    }

    static func ms(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// The page in a real window, laid out as the display cycle does it (constraints, then layout).
    final class Page {
        let window: NSWindow
        let home: MacScreenHomeView
        init() {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 900))
            window.contentView = root
            home = MacScreenHomeView(host: MacScreenShareHost(work: BackgroundWork()), actions: MacScreenHomeActions())
            home.frame = root.bounds
            root.addSubview(home)
            home.resolveColors()
        }

        /// One display-cycle pass: what `NSDisplayCycleFlush` runs (`updateConstraintsIfNeeded`, then layout).
        func displayCycle() {
            window.updateConstraintsIfNeeded()
            window.layoutIfNeeded()
        }

        func show(_ snapshot: MacScreenHomeSnapshot) {
            home.build(snapshot)
            home.layoutPage()
            displayCycle()
        }

        var census: Census { MacScreenHomeConstraintBoundTests.census(window.contentView!) }
    }

    /// The window's constraint system does not grow with the device list: 600 hosts hold about what 150 do.
    @Test func constraintSystemStaysFlatAsHostsGrow() {
        let small = Page()
        small.show(Self.snapshot(150))
        let large = Page()
        large.show(Self.snapshot(600))
        let s = small.census, l = large.census
        print("MACSCREEN_BOUND hosts150 \(s) hosts600 \(l)")
        // Before the lazy rows (cmux#67572) every row was built: views and constraints grew ~4x from 150 to 600.
        #expect(l.views <= s.views + s.views / 4, "views grew with hosts: 150 -> \(s), 600 -> \(l)")
        #expect(l.constraints <= s.constraints + s.constraints / 4, "constraints grew with hosts: 150 -> \(s), 600 -> \(l)")
        // A fleet-sized page holds a screenful of rows, not the fleet (2414 views for 150 hosts before the fix).
        #expect(l.views < 1500, "600 hosts hold \(l)")
        small.window.close()
        large.window.close()
    }

    /// A presence change on a fleet-sized page, then the window's display-cycle pass (the hang's own frame):
    /// 40 changes at 600 hosts, the worst pass bounded.
    @Test func displayCycleAfterPresenceChangeIsBounded() {
        let page = Page()
        page.show(Self.snapshot(600))
        var worst = 0.0, total = 0.0
        for i in 0..<40 {
            page.home.build(Self.snapshot(600, bump: i))
            page.home.layoutPage()
            let t = Self.ms { page.displayCycle() }
            worst = max(worst, t)
            total += t
        }
        print("MACSCREEN_BOUND hosts600 presence40 display_cycle_total_ms=\(total) display_cycle_max_ms=\(worst) \(page.census)")
        // Hang-watch files a hang past 2 s; a CI Mac under load gets 10x headroom on what a quiet one measures.
        #expect(worst < 500, "display-cycle pass after a presence change took \(worst) ms at 600 hosts")
        page.window.close()
    }
}
