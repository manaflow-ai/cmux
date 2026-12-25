import AppKit
@testable import CmuxNextDevices
@testable import CmuxNextDesign
@testable import CmuxNextMacScreen
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// Leo, 2026-11-29: "i seemed to beachball extremely hard on the scren sharing screen like there were so many
/// hosts and it just lagged everything". The Screen Sharing page with a fleet-sized device list (150 hosts, as
/// acpmux lists ~137 machines): one full build, a presence storm (one host changes per turn, 150 turns) and a
/// permission-reply storm (one host's permission list lands per turn, 150 turns, as `readPermissions` read them
/// one by one). Each prints `MACSCREEN_PERF` lines (ms) and bounds the worst main-thread block.
@MainActor @Suite(.serialized, .closesItsWindows) struct MacScreenHomeManyHostsPerfTests {
    static let count = 150

    static func hubDevices(_ n: Int = count) -> [HubDevice] {
        (0..<n).map { i in
            HubDevice(id: "host-\(i)", name: "lane-\(i)", platform: i % 9 == 0 ? .linux : .macos,
                      macScreenShared: i % 3 != 0, online: i % 4 != 0)
        }
    }

    static func snapshotDevices(_ n: Int = count, bump: Int? = nil) -> [MacScreenHomeSnapshot.Device] {
        (0..<n).map { i in
            let scope: DeviceScope = i == bump ? .view : (i % 5 == 0 ? .ask : .full)
            return .init(id: "host-\(i)", name: "lane-\(i)", isPhone: false, online: i % 4 != 0,
                         macScreenShared: i % 3 != 0, access: MacScreenAccess(scope), platform: .macos)
        }
    }

    final class Window {
        let window: NSWindow
        let root: NSView
        init() {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 900))
            window.contentView = root
        }
        func host(_ home: MacScreenHomeView) {
            home.frame = root.bounds
            root.addSubview(home)
        }
    }

    static func ms(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Lets the main actor run what a change scheduled (the page's render), and times the slowest of those turns.
    static func drain() async -> Double {
        var worst = 0.0
        for _ in 0..<4 {
            let start = ContinuousClock.now
            await Task.yield()
            let d = ContinuousClock.now - start
            worst = max(worst, Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        return worst
    }

    /// One build of 150 rows, then 150 presence changes (one host's access each), each built as the page would.
    @Test func buildAndPresenceStorm() {
        let w = Window()
        let home = MacScreenHomeView(host: MacScreenShareHost(work: BackgroundWork()), actions: MacScreenHomeActions())
        w.host(home)
        home.resolveColors()
        let first = Self.ms {
            home.build(MacScreenHomeSnapshot(devices: .list(Self.snapshotDevices()), sharingLook: .list, devicesLook: .offlineLines))
            home.layoutPage()
        }
        var worst = 0.0, total = 0.0
        for i in 0..<Self.count {
            let t = Self.ms {
                home.build(MacScreenHomeSnapshot(devices: .list(Self.snapshotDevices(bump: i)), sharingLook: .list, devicesLook: .offlineLines))
                home.layoutPage()
            }
            worst = max(worst, t)
            total += t
        }
        print("MACSCREEN_PERF build150_ms=\(first) presence_storm_total_ms=\(total) presence_storm_max_ms=\(worst)")
        w.window.close()
    }

    /// The live page over a hub with 150 hosts: time to first draw, then one permission reply per turn.
    @Test func permissionReplyStorm() async {
        let w = Window()
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-perf-\(UUID().uuidString)/screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let hub = DeviceHub.fixture(devices: Self.hubDevices())
        pages.hub = hub
        var home: MacScreenHomeView?
        let open = Self.ms {
            let made = MacScreenHomeView(host: pages.host, actions: .init(), devices: .init(pages: pages))
            w.host(made)
            made.layoutPage()
            home = made
        }
        _ = await Self.drain()
        var worst = 0.0
        let start = ContinuousClock.now
        for i in 0..<Self.count {
            hub.showFixturePermissions(host: "host-\(i)", [HubPermission(viewerId: hub.identity.id, scope: i % 2 == 0 ? .view : .full)])
            worst = max(worst, await Self.drain())
        }
        let d = ContinuousClock.now - start
        let total = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        print("MACSCREEN_PERF open150_ms=\(open) permission_storm_total_ms=\(total) permission_storm_max_turn_ms=\(worst)")
        #expect(home?.shown != nil)
        w.window.close()
    }
}
