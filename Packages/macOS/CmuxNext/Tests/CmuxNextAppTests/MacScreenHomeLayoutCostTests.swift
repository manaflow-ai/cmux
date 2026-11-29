import AppKit
@testable import CmuxNextMacScreen
import CmuxNextTestSupport
import Foundation
import Testing

/// The Screen Sharing page's layout pass (cmuxterm-hq#40967, hang-watch 1a578a5de1: 3.5 s of main thread in
/// `MacScreenHomeView.layoutPage` under `systemLayoutSizeFittingSize`, five reports in a minute on cosmic-gray).
/// The document's height is the column's solved height, not a second whole-page solve, and a pass stays cheap
/// with many devices.
@MainActor @Suite(.serialized, .closesItsWindows) struct MacScreenHomeLayoutCostTests {
    static func devices(_ count: Int) -> [MacScreenHomeSnapshot.Device] {
        (0..<count).map { i in
            .init(id: "mac-\(i)", name: "Mac number \(i) with a name long enough to wrap in a narrow pane", isPhone: false,
                  online: i % 3 != 0, macScreenShared: i % 2 == 0, access: MacScreenAccess(.ask))
        }
    }

    /// The page in a window, and its document and column (found by walking: both are private to the page).
    static func page(devices count: Int) throws -> (window: NSWindow, home: MacScreenHomeView, document: NSView, column: NSView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 600))
        window.contentView = root
        let home = MacScreenHomeView(host: MacScreenShareHost(), actions: MacScreenHomeActions())
        home.frame = root.bounds
        home.autoresizingMask = [.width, .height]
        root.addSubview(home)
        home.build(MacScreenHomeSnapshot(devices: .list(devices(count)), sharingLook: .list, devicesLook: .classic))
        home.layoutPage()
        let scroll = try #require(home.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try #require(scroll.documentView)
        let column = try #require(document.subviews.first)
        return (window, home, document, column)
    }

    @Test func theDocumentIsAsTallAsTheFittedColumnAtEveryWidth() throws {
        let page = try Self.page(devices: 12)
        defer { page.window.close() }
        for width in [720.0, 480, 360, 900, 300, 720] as [CGFloat] {
            page.home.setFrameSize(NSSize(width: width, height: 600))
            page.home.layoutPage()
            let fitted = ceil(page.column.fittingSize.height) + 72
            let expected = max(page.home.bounds.height, fitted)
            #expect(abs(page.document.frame.height - expected) <= 1, "width \(width): document \(page.document.frame.height), fitted \(expected)")
        }
    }

    /// Duress: 200 devices, 40 resizes. Prints the BENCH line the PR quotes; the bound catches a whole-page solve per
    /// pass coming back, with room for a loaded runner.
    @Test func manyResizesWithManyDevicesStayCheap() throws {
        let page = try Self.page(devices: 200)
        defer { page.window.close() }
        let widths: [CGFloat] = (0..<40).map { 320 + CGFloat($0 % 8) * 70 }
        let clock = ContinuousClock()
        let took = clock.measure {
            for width in widths {
                page.home.setFrameSize(NSSize(width: width, height: 600))
                page.home.layoutPage()
            }
        }
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        print("BENCH mac-screen-home layoutPage: 200 devices x 40 resizes \(String(format: "%.3f", seconds)) s")
        #expect(seconds < 4, "40 layout passes took \(seconds) s")
    }
}
