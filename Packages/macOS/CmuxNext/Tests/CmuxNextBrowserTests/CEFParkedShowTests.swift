import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Blank page after a workspace switch, NIGHTLY 1.0.0-nightly.4769308235701 (2026-12-06): a workspace not shown for a
/// while showed only the pane's ground where its Chromium page belonged; reload did nothing, and only a switch to
/// another tab of the pane and back drew the page. The hover warm-up builds that workspace's view ahead, parked at
/// alpha 0 and never hidden (`addPrewarmedSubview`, `WorkspaceContentView.setParked(true)`). At the click its panes
/// resume and mount the page under the still-parked view (`WindowController.show`: `unpark`, then `root.show`), so
/// `CEFTabContentView.viewDidMoveToWindow` counts it hidden and presents nothing; `root.show` then unparks the view
/// with no unhide (it was never hidden), and the parking change only laid the container out. The tab must show on
/// that change as on an unhide, and leave its host on the reverse one.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFParkedShowTests {
    @Test func aTabMountedUnderAParkedViewShowsWhenItUnparksWithNoUnhide() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.parked.addSubview(rig.tab.contentView)
        #expect(rig.host.visibleTab == nil, "under a parked view the tab is not shown")

        rig.parked.setParked(false)

        #expect(rig.host.visibleTab === rig.tab, "the unparked tab takes its pane's host")
        #expect(rig.host.hostView.superview === rig.tab.contentView)
    }

    @Test func aShownTabParkedWithoutAHideLeavesItsHost() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.parked.setParked(false)
        rig.parked.addSubview(rig.tab.contentView)
        #expect(rig.host.visibleTab === rig.tab)

        rig.parked.setParked(true)

        #expect(rig.host.visibleTab == nil, "a parked tab lets the host go, as on a hide")
    }

    /// Hidden parking (`WindowRootView.withdraw` and `show`) is unchanged: the unhide shows the tab, and the parking
    /// change while hidden reaches nobody.
    @Test func hiddenParkingStillShowsTheTabOnItsUnhide() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.parked.isHidden = true
        rig.parked.addSubview(rig.tab.contentView)

        rig.parked.setParked(false) // `root.show`: unparked while still hidden
        #expect(rig.host.visibleTab == nil, "still hidden: not shown")
        rig.parked.isHidden = false

        #expect(rig.host.visibleTab === rig.tab)
    }

    /// A parked view in a window, holding one Chromium tab of a pane (no browser made: none is needed to show it).
    @MainActor private final class Rig {
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-parked-show-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime: CEFRuntime
        let host: CEFPaneHost
        let tab: CEFTab
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        let parked = ParkedView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        init() throws {
            runtime = CEFRuntime(shim: try ParkedShim.library(), storage: CEFProfileStorage(root: root))
            host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
            tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            tab.setContentVisible(true) // the content lifecycle revealed it (`PaneController.showSelected` before `root.show`)
            parked.setParked(true)
            window.contentView?.addSubview(parked)
        }

        /// The tab's view leaves while the runtime is alive (see `CEFQuitCreationTests.unhideParkedTab`). The rig stays
        /// alive to the end of the run (`kept`): the tab and its host read the runtime `unowned` from work queued after
        /// the test returns, as `CEFPageClosingGroundTests.Rig` does.
        func close() {
            tab.contentView.removeFromSuperview()
            window.closeAfterTest()
            Self.kept.append(self)
        }

        static var kept: [Rig] = []
    }

    /// `WorkspaceContentView`'s parking: off screen while in the window, set without hiding.
    final class ParkedView: NSView, ParkingContainer {
        private(set) var isParkedOffScreen = false
        func setParked(_ parked: Bool) {
            guard parked != isParkedOffScreen else { return }
            isParkedOffScreen = parked
            notifyParkingChange()
        }
    }
}

/// A shim whose every function does nothing and returns 0 (fork API 28).
private nonisolated enum ParkedShim {
    static func library() throws -> CEFShimLibrary {
        let version: @convention(c) () -> Int32 = { 28 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            name == "cmux_shim_fork_api_version" ? unsafeBitCast(version, to: UnsafeMutableRawPointer.self) : unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
        }
    }
}
