import AppKit
@testable import CmuxNextMacScreen
import CmuxNextTestSupport
import Testing

/// Field hang hq#40963 (7d24674eca): 6-16 s on main in `-[NSISEngine optimize]`, entered from the window's own
/// display-cycle `updateConstraintsIfNeeded`. This times that pass on the Screen Sharing home page for a page
/// of many device rows: after a resize, after a rebuild of the same rows, and after a quiet pass.
@MainActor @Suite(.closesItsWindows) struct MacScreenHomeConstraintPassTests {
    static func devices(_ count: Int) -> [MacScreenHomeSnapshot.Device] {
        (0..<count).map { i in
            .init(id: "dev-\(i)", name: "Mac \(i) with a name long enough to wrap in a narrow page", isPhone: false,
                  online: i % 3 != 0, macScreenShared: true, access: MacScreenAccess(.ask))
        }
    }

    static func snapshot(_ count: Int) -> MacScreenHomeSnapshot {
        MacScreenHomeSnapshot(devices: .list(devices(count)),
                              keyboard: .init(enabled: false, needsAccessibility: false), sharingLook: .list)
    }

    /// One display cycle's constraint and layout work, the way AppKit runs it before a frame.
    static func cycle(_ window: NSWindow) -> Duration {
        let start = ContinuousClock.now
        window.updateConstraintsIfNeeded()
        window.layoutIfNeeded()
        return ContinuousClock.now - start
    }

    static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    @Test(arguments: [50, 200, 400])
    func displayCyclePassStaysBounded(rows: Int) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let home = MacScreenHomeView(host: MacScreenShareHost(), actions: MacScreenHomeActions())
        home.frame = NSRect(x: 0, y: 0, width: 720, height: 640)
        home.autoresizingMask = [.width, .height]
        window.contentView = home

        home.build(Self.snapshot(rows))
        let first = Self.cycle(window)

        var resizes = Duration.zero
        for width in [700, 520, 420, 640, 720] {
            window.setContentSize(NSSize(width: CGFloat(width), height: 640))
            resizes += Self.cycle(window)
        }

        var rebuilds = Duration.zero
        for _ in 0..<5 {
            home.build(Self.snapshot(rows))
            rebuilds += Self.cycle(window)
        }

        var quiet = Duration.zero
        for _ in 0..<50 {
            home.needsLayout = true
            quiet += Self.cycle(window)
        }

        print(String(format: "HOME-CONSTRAINT-PASS-BENCH rows=%d first_ms=%.1f resize_avg_ms=%.1f rebuild_avg_ms=%.1f quiet_avg_ms=%.2f",
                     rows, Self.ms(first), Self.ms(resizes) / 5, Self.ms(rebuilds) / 5, Self.ms(quiet) / 50))
        // A frame is 16 ms; a hang is 250 ms. One pass of a page this size has to stay well under a hang.
        #expect(Self.ms(resizes) / 5 < 250, "resize pass, \(rows) rows")
        #expect(Self.ms(rebuilds) / 5 < 250, "rebuild pass, \(rows) rows")
        #expect(Self.ms(quiet) / 50 < 5, "quiet pass, \(rows) rows")
    }
}
