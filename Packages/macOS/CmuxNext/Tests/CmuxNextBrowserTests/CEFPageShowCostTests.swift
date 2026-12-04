import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Perf wave 2 (WP9): what Chromium does when a pane switches between its two page tabs. All tabs of a pane share one
/// host view (`CEFPaneHost.hostView`), which moves into the shown tab's container.
/// - The host moved shown into the shown container and was hidden right after, until the content lifecycle revealed the
///   tab: Chromium showed the page, hid it and showed it again in one switch (browser switch bench: 20 of the 29 samples
///   of `CEFPaneHost.present`). `VisibilityProbe` stands in for Chromium's page view: AppKit tells it each time it
///   turns visible or hidden through an ancestor.
/// - Each show sent the page's background color again, and Chromium repaints the page area at each one (a 34.5 ms stall
///   in one page's show).
/// - The hidden tab's container holds no host, so a pane resized while it is hidden shows it at the right size.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFPageShowCostTests {
    /// A pane (400 x 300 points, in a window) with two page tabs: browser 10 shown, browser 11 hidden and concealed.
    struct Pane {
        let runtime: CEFRuntime, host: CEFPaneHost, first: CEFTab, second: CEFTab, window: NSWindow, root: URL

        func close() {
            window.close()
            try? FileManager.default.removeItem(at: root)
        }

        /// What a switch does: the chrome parks the leaving page and unhides the coming one (`BrowserPageArea`), and the
        /// content lifecycle conceals one and reveals the other.
        func hide(_ tab: CEFTab) {
            tab.container.isHidden = true
            tab.setContentVisible(false)
        }

        func show(_ tab: CEFTab) {
            tab.container.isHidden = false
            tab.setContentVisible(true)
        }
    }

    static func pane() throws -> Pane {
        ShowSpyShim.reset()
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-page-show-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: try ShowSpyShim.library(), storage: CEFProfileStorage(root: root))
        // Outlives the test: a shown tab schedules work that reads its runtime after the test returned.
        _ = Unmanaged.passRetained(runtime)
        ShowSpyShim.runtime = runtime
        let key = CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default)
        let host = CEFPaneHost(key: key, runtime: runtime)
        runtime.hosts[key] = host
        host.endOfTurn = { $0() }
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let first = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(first)
        first.container.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView?.addSubview(first.container)
        host.createDeferred()
        runtime.handle(.afterCreated(browser: 10, request: try #require(runtime.pendingWindows.keys.first), window: 1))
        let second = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        host.add(second)
        second.setContentVisible(false)
        second.container.isHidden = true
        second.container.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView?.addSubview(second.container)
        host.ensureCreated(second)
        #expect([first.browserID, second.browserID] == [10, 11], "both tabs have their browser")
        #expect(host.hostView.superview === first.container, "the first tab shows")
        return Pane(runtime: runtime, host: host, first: first, second: second, window: window, root: root)
    }

    /// A switch to the hidden tab shows its page once: no show and hide while the host moves into its container.
    @Test func aSwitchShowsTheComingPageOnce() throws {
        let pane = try Self.pane()
        defer { pane.close() }
        let probe = VisibilityProbe(frame: pane.host.hostView.bounds)
        pane.host.hostView.addSubview(probe)
        pane.hide(pane.first)
        let (hides, unhides) = (probe.hides, probe.unhides)

        pane.show(pane.second)

        #expect(pane.host.hostView.superview === pane.second.container)
        #expect(!pane.host.hostView.isHiddenOrHasHiddenAncestor, "the page shows")
        #expect(probe.unhides - unhides == 1, "the page turned visible \(probe.unhides - unhides) times in one show")
        #expect(probe.hides - hides == 0, "the page was hidden \(probe.hides - hides) times in its own show")
    }

    /// Switches back and forth with no theme change send no background color: the page already has it.
    @Test func switchesSendNoBackgroundColorThePageHas() throws {
        let pane = try Self.pane()
        defer { pane.close() }
        // One round first: a page's first show in the window may take the window's theme.
        pane.hide(pane.first)
        pane.show(pane.second)
        pane.hide(pane.second)
        pane.show(pane.first)
        ShowSpyShim.backgrounds = []

        for _ in 0..<3 {
            pane.hide(pane.first)
            pane.show(pane.second)
            pane.hide(pane.second)
            pane.show(pane.first)
        }

        #expect(ShowSpyShim.backgrounds.isEmpty, "background colors sent on switches: \(ShowSpyShim.backgrounds)")
    }

    /// The hidden page's renderer ends (a crash): the new renderer need not have its background color, so its next show
    /// sends it once again, and the shows after that send nothing.
    @Test func aPageWhoseRendererEndedSendsItsBackgroundOnceAgainAtItsNextShow() throws {
        let pane = try Self.pane()
        defer { pane.close() }
        pane.hide(pane.first)
        pane.show(pane.second)
        pane.hide(pane.second)
        pane.show(pane.first)
        ShowSpyShim.backgrounds = []

        pane.runtime.handle(.renderTerminated(browser: 11, status: 2, code: 11, text: "crashed"))
        pane.hide(pane.first)
        pane.show(pane.second)

        #expect(ShowSpyShim.backgrounds == [11], "background colors sent at the show after the renderer ended: \(ShowSpyShim.backgrounds)")

        pane.hide(pane.second)
        pane.show(pane.first)
        pane.hide(pane.first)
        pane.show(pane.second)

        #expect(ShowSpyShim.backgrounds == [11], "background colors sent on the later switches: \(ShowSpyShim.backgrounds)")
    }

    /// A main-frame commit with no `loadStart` (a back/forward-cache restore, a prerender activation) can show another
    /// renderer, which need not have the page's background color: the address change it reports makes the next show
    /// send the color once again, and the shows after that send nothing.
    @Test func aCommitWithNoLoadStartSendsTheBackgroundOnceAgainAtTheNextShow() throws {
        let pane = try Self.pane()
        defer { pane.close() }
        pane.hide(pane.first)
        pane.show(pane.second)
        pane.hide(pane.second)
        pane.show(pane.first)
        ShowSpyShim.backgrounds = []

        pane.runtime.handle(.address(browser: 11, url: "https://example.test/restored"))
        pane.hide(pane.first)
        pane.show(pane.second)

        #expect(ShowSpyShim.backgrounds == [11], "background colors sent at the show after a commit with no load start: \(ShowSpyShim.backgrounds)")

        pane.hide(pane.second)
        pane.show(pane.first)
        pane.hide(pane.first)
        pane.show(pane.second)

        #expect(ShowSpyShim.backgrounds == [11], "background colors sent on the later switches: \(ShowSpyShim.backgrounds)")
    }

    /// The pane is resized while the second tab is hidden; the switch to it gives the page no other size than the pane's.
    @Test func aPaneResizedWhileAPageIsHiddenShowsItAtTheNewSizeWithoutASecondResize() throws {
        let pane = try Self.pane()
        defer { pane.close() }
        let resized = NSRect(x: 0, y: 0, width: 500, height: 350)
        for tab in [pane.first, pane.second] { tab.container.frame = resized }
        #expect(pane.host.hostView.frame.size == resized.size, "the shown page follows its pane")
        let host = pane.host.hostView
        let frames = FrameSizes(host)

        pane.hide(pane.first)
        pane.show(pane.second)

        #expect(host.superview === pane.second.container)
        #expect(host.frame.size == resized.size)
        #expect(frames.sizes.count <= 1 && frames.sizes.allSatisfy { $0 == resized.size }, "the page took sizes \(frames.sizes) in its show")
    }
}

/// The sizes a view's frame takes, from its frame notices.
@MainActor private final class FrameSizes: NSObject {
    var sizes: [CGSize] = []
    private let view: NSView

    init(_ view: NSView) {
        self.view = view
        super.init()
        view.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification, object: view)
    }

    @objc private func changed() {
        sizes.append(view.frame.size)
    }
}

/// Records each time AppKit tells it that it turned hidden or visible, as Chromium's page view hears it.
private final class VisibilityProbe: NSView {
    var hides = 0, unhides = 0
    override func viewDidHide() {
        super.viewDidHide()
        hides += 1
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        unhides += 1
    }
}

/// Stand-in shim functions: `cmux_shim_create_window` reports the browser started; `cmux_shim_tab_add` gives browser 11
/// and runs its OnAfterCreated before it returns, as production's shim does; `cmux_shim_browser_set_background_color`
/// records the browser it was sent to; `cmux_shim_tab_window_id` answers window 1; `cmux_shim_fork_api_version` reports
/// 27; every other function does nothing and returns 0.
private nonisolated enum ShowSpyShim {
    nonisolated(unsafe) static var backgrounds: [Int32] = []
    nonisolated(unsafe) static weak var runtime: CEFRuntime?

    static func reset() {
        backgrounds = []
        runtime = nil
    }

    static func library() throws -> CEFShimLibrary {
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        let tabAdd: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32 = { _, _, _, _ in
            MainActor.assumeIsolated {
                ShowSpyShim.runtime?.handle(.afterCreated(browser: 11, request: 0, window: 1))
            }
            return 11
        }
        let background: @convention(c) (Int32, UInt32) -> Int32 = { browser, _ in
            ShowSpyShim.backgrounds.append(browser)
            return 1
        }
        let tabWindowID: @convention(c) (Int32) -> Int32 = { _ in 1 }
        let forkAPIVersion: @convention(c) () -> Int32 = { 27 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_add": unsafeBitCast(tabAdd, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_browser_set_background_color": unsafeBitCast(background, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_window_id": unsafeBitCast(tabWindowID, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_fork_api_version": unsafeBitCast(forkAPIVersion, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
