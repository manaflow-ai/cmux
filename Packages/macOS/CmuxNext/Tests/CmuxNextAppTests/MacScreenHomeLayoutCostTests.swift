import AppKit
@testable import CmuxNextMacScreen
import Testing

/// Field hangs hq#40967 (1a578a5de1, ac5de86357, 871c773b84): `MacScreenHomeView.layoutPage` ran a whole second
/// constraint solve of the page (`column.fittingSize`) on every layout pass, 3.2-3.6 s a time in the field. A
/// layout of an unchanged page now measures nothing; a new width or new rows measure once.
@MainActor @Suite struct MacScreenHomeLayoutCostTests {
    static func devices(_ count: Int) -> [MacScreenHomeSnapshot.Device] {
        (0..<count).map { i in
            .init(id: "dev-\(i)", name: "Mac \(i) with a name long enough to wrap in a narrow page", isPhone: false,
                  online: i % 3 != 0, macScreenShared: true, access: MacScreenAccess(.ask))
        }
    }

    @Test func repeatedLayoutOfAnUnchangedPageMeasuresNothing() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let home = MacScreenHomeView(host: MacScreenShareHost(), actions: MacScreenHomeActions())
        home.frame = NSRect(x: 0, y: 0, width: 720, height: 640)
        home.autoresizingMask = [.width, .height]
        window.contentView = home
        home.build(MacScreenHomeSnapshot(devices: .list(Self.devices(200)),
                                         keyboard: .init(enabled: false, needsAccessibility: false), sharingLook: .list))
        print("DIAG built \(ContinuousClock.now)"); fflush(stdout)
        home.layoutPage()
        print("DIAG laid out \(ContinuousClock.now)"); fflush(stdout)
        home.layoutSubtreeIfNeeded()
        let tall = home.subviews.compactMap { ($0 as? NSScrollView)?.documentView?.frame.height }.first ?? 0
        #expect(tall > 640, "200 rows make the document taller than the page")

        let before = home.pageMeasures
        let start = ContinuousClock.now
        for _ in 0..<500 {
            home.needsLayout = true
            home.layoutSubtreeIfNeeded()
            home.layoutPage()
        }
        let spent = ContinuousClock.now - start
        print("DIAG 500 passes \(spent)"); fflush(stdout)
        #expect(home.pageMeasures == before, "an unchanged page is not measured again")
        #expect(spent < .milliseconds(500), "500 layout passes of an unchanged 200-row page: \(spent)")

        // A narrower page wraps differently: measured once, and the document follows the column.
        window.setContentSize(NSSize(width: 420, height: 640))
        home.layoutSubtreeIfNeeded()
        home.layoutPage()
        print("DIAG narrowed \(ContinuousClock.now)"); fflush(stdout)
        #expect(home.pageMeasures > before)
        let narrow = home.subviews.compactMap { ($0 as? NSScrollView)?.documentView?.frame.height }.first ?? 0
        #expect(narrow >= tall, "wrapped rows are not shorter")
        let after = home.pageMeasures
        home.layoutPage()
        #expect(home.pageMeasures == after)
    }
}
