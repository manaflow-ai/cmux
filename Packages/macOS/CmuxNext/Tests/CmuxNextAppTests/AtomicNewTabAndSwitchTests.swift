import AppKit; import CmuxNextDesignTestSupport
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
@testable import CmuxNextSettings
import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Observation
import Testing

/// Regression coverage for Track C: atomic New Tab sizing/binding, fast browser tab-to-tab switching,
/// `drawsInHostLayer` for in-tree pages, `inTreePages` default on, and in-tree
/// post-close Cmd+W focus return on already-loaded tabs.
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesHeld)
struct AtomicNewTabAndSwitchTests {
    private static var runtimes: [CEFRuntime] = []

    private final class KeyView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private final class ShownCmuxWindow: NSWindow, FocusRouting {
        var routeInFlight: FocusRoute?
        override var isVisible: Bool { true }
        override var occlusionState: NSWindow.OcclusionState { .visible }

        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            let routeTarget = routeInFlight != nil ? responder : nil
            if InTreePages.shared.focus.refuses(responder, in: self, event: nil, focusModelApplies: false, focusedPane: { nil },
                                              paneOf: { _ in nil }, routeTarget: routeTarget) { return false }
            return super.makeFirstResponder(responder)
        }
    }

    private final class FakePumpTimer: CEFPumpTimer {
        var onFire: (() -> Void)?
        func arm(after delay: TimeInterval, tolerance: TimeInterval) {}
        func disarm() {}
        func invalidate() { onFire = nil }
    }

    /// Mutable C-callback state holder (nonisolated class, not an empty namespace enum).
    private nonisolated final class ShimSpy {
        nonisolated(unsafe) static var active: ShimSpy?
        nonisolated(unsafe) var activated: [Int32] = []
        nonisolated(unsafe) var focused: [Int32] = []
        nonisolated(unsafe) var onActivate: ((Int32) -> Void)?
        nonisolated(unsafe) var onFocus: ((Int32) -> Void)?
        nonisolated(unsafe) var onTabAdd: ((Bool) -> Int32)?

        static func library(forkAPI: Int32 = 39) throws -> CEFShimLibrary {
            let version: @convention(c) () -> Int32 = { 39 }
            let version29: @convention(c) () -> Int32 = { 29 }
            let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
            let tabAdd: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32 = { _, _, _, activate in
                ShimSpy.active?.onTabAdd?(activate == 1) ?? 0
            }
            let tabActivate: @convention(c) (Int32) -> Int32 = { browser in
                ShimSpy.active?.activated.append(browser)
                ShimSpy.active?.onActivate?(browser)
                return 1
            }
            let setFocus: @convention(c) (Int32, Int32) -> Void = { browser, focused in
                guard focused == 1 else { return }
                ShimSpy.active?.focused.append(browser)
                ShimSpy.active?.onFocus?(browser)
            }
            let nothing: @convention(c) () -> Int = { 0 }
            return try CEFShimLibrary.resolving { name in
                switch name {
                case "cmux_shim_fork_api_version":
                    unsafeBitCast(forkAPI == 29 ? version29 : version, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_tab_add": unsafeBitCast(tabAdd, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_tab_activate": unsafeBitCast(tabActivate, to: UnsafeMutableRawPointer.self)
                case "cmux_shim_set_focus": unsafeBitCast(setFocus, to: UnsafeMutableRawPointer.self)
                default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
                }
            }
        }
    }

    final class ObservingContentView: NSView {
        var onShown: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, !isHidden { onShown?() }
        }
        override func viewDidUnhide() {
            super.viewDidUnhide()
            if window != nil { onShown?() }
        }
    }

    @Observable
    final class RecordingBrowserTab: BrowserTab, BrowserFreezing {
        let id: BrowserTabID
        let engineKind: BrowserEngineKind = .cef
        let profileID: BrowserProfileID = .default
        let presentation: BrowserPresentation = .inView
        private(set) var state: BrowserTabState
        let favicon: NSImage? = nil
        let pendingPrompts: [BrowserPrompt] = []
        @ObservationIgnored weak var delegate: (any BrowserTabDelegate)?
        @ObservationIgnored weak var keyRouter: (any BrowserKeyRouting)?
        @ObservationIgnored let observingView = ObservingContentView()
        @ObservationIgnored var contentView: NSView { observingView }
        @ObservationIgnored var events: [String] = []
        @ObservationIgnored private(set) var visible = false

        init(id: String, url: String) {
            self.id = BrowserTabID(rawValue: id)
            var initial = BrowserTabState(url: URL(string: url), title: id)
            initial.phase = .finished
            state = initial
            observingView.onShown = { [weak self] in
                guard let self else { return }
                self.events.append("shown:visible=\(self.visible)")
            }
        }

        @discardableResult
        func setFrozen(_ frozen: Bool) -> Bool {
            events.append(frozen ? "freeze" : "thaw")
            return true
        }

        func setContentVisible(_ visible: Bool) {
            self.visible = visible
            events.append("visible(\(visible))")
        }

        func load(_ url: URL) {}
        func reload() {}
        func goBack() {}
        func goForward() {}
        func stop() {}
        func setFocused(_ focused: Bool) {}
        func snapshot() async throws -> CGImage { throw BrowserTabError.snapshotUnavailable }
        func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue {
            .string(#"{"media":false,"form":false,"plays":false}"#)
        }
        func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult { .none }
        func clearFind() {}
        func setZoom(_ zoom: Double) {}
        func exitContentFullscreen() {}
        func showDevTools() {}
        func close() {}
    }

    private static func makeRuntime(forkAPI: Int32 = 39) throws -> (CEFRuntime, ShimSpy, URL) {
        let spy = ShimSpy()
        ShimSpy.active = spy
        let root = FileManager.default.temporaryDirectory.appending(path: "atomic-switch-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: try ShimSpy.library(forkAPI: forkAPI), storage: CEFProfileStorage(root: root))
        runtimes.append(runtime)
        return (runtime, spy, root)
    }

    private static func makeSampleImage(width: Int = 64, height: Int = 48) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    private static func visibleImageViews(in view: NSView) -> [NSImageView] {
        view.subviews.flatMap { sub -> [NSImageView] in
            guard !sub.isHidden else { return [] }
            let own = (sub as? NSImageView).flatMap { $0.image != nil ? [$0] : nil } ?? []
            return own + visibleImageViews(in: sub)
        }
    }

    // MARK: 1. drawsInHostLayer for in-tree pages

    @Test func pageDrawsInHostLayerIsTrueWhenHostedInTree() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil); ShimSpy.active = nil }
        let (runtime, _, root) = try Self.makeRuntime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = ShownCmuxWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-in-tree"), profile: .default), runtime: runtime)
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tab.contentView.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
        host.add(tab)
        host.ensureCreated(tab)
        let request = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: 11, request: request, window: 1))
        try #require(window.contentView).addSubview(tab.contentView)
        #expect(!tab.pageDrawsInHostLayer, "neither layer hosting nor in-tree is attached yet")

        let pageView = KeyView()
        var scheduled: [@MainActor @Sendable () -> Void] = []
        host.hostView.inTree.schedule = { scheduled.append($0) }
        let calls = CEFInTreeCalls(setInTreeHosting: { _, container in
            guard let container else { pageView.removeFromSuperview(); return nil }
            pageView.frame = container.bounds
            container.addSubview(pageView, positioned: .below, relativeTo: nil)
            return pageView
        }, contentView: { _ in nil })
        #expect(host.hostView.inTree.pageWindowCreated(browser: 11, calls: calls))
        for block in scheduled { block() }
        try #require(host.hostView.inTree.isInTree)
        #expect(host.hostView.layerHosting.page == nil)
        #expect(tab.pageDrawsInHostLayer, "in-tree pages draw in the host window's view/layer tree")
        #expect(CEFPageChromiumPage(tab: tab, pageID: "chat-1").drawsInHostLayer)
    }

    // MARK: 2. inTreePages defaults to true and honors env and file overrides

    @Test func inTreePagesDefaultsToTrueAndHonorsEnvAndFileOverrides() throws {
        defer { InTreePages.shared.setForTesting(requested: nil) }
        #expect(InTreePages.decide(fileOverride: nil, environment: [:]) == (true, "default"))
        #expect(InTreePages.decide(fileOverride: nil, environment: [InTreePages.environmentKey: "1"]) == (true, "environment"))
        #expect(InTreePages.decide(fileOverride: false, environment: [InTreePages.environmentKey: "1"]) == (true, "environment"))
        #expect(InTreePages.decide(fileOverride: false, environment: [:]) == (false, "file"))
        #expect(InTreePages.decide(fileOverride: true, environment: [InTreePages.environmentKey: "0"]) == (false, "environment"))
        InTreePages.shared.setForTesting(requested: nil)
        InTreePages.shared.latch(fileOverride: nil, environment: [:])
        #expect(InTreePages.shared.isRequested && InTreePages.shared.buildDefault)
        InTreePages.shared.setForTesting(requested: false)
        let shim = try ShimSpy.library()
        #expect(!CEFMessagePump.runsAtSteps(shim: shim, environment: [:]), "step pump passes stay gated off when inTreePages is off")
    }

    // MARK: 3. NewTabSparePool parked height reserves NewTabOmnibarRow height

    @Test func parkedNewTabSpareReservesOmnibarRowHeightWithoutDoubleSubtraction() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let folder = FileManager.default.temporaryDirectory.appending(path: "spare-height-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let html = folder.appending(path: "index.html")
        try Data("<html><body>New Tab</body></html>".utf8).write(to: html)

        let window = ShownCmuxWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        let root = try #require(window.contentView)
        let scale = window.backingScaleFactor
        let barHeight = NewTabOmnibarRow.toolbarRowHeight(scale: scale)
        #expect(barHeight > 0)

        let hosting = FakeChromiumHosting()
        let model = AgentPaneModel(host: services.agentTabs.host, newTab: NewTabPage.sparePage(services))
        let view = try #require(AgentPaneView(model: model, source: .bundled(html), pageHost: true, testRoot: true, chromium: hosting))
        defer { view.close() }
        NewTabPageMachine.reserveOmnibarRowHeight(on: view)
        let paneBounds = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.frame = paneBounds
        root.addSubview(view)
        if let start = view.page?.chromiumStart { await start.value }
        view.layoutSubtreeIfNeeded()
        model.markPainted()

        let expectedHeight = paneBounds.height - barHeight + AgentPaneTopBar.chromiumFrameBand
        #expect(abs(view.pageContent.frame.height - expectedHeight) <= 0.5,
                "parked spare page height \(view.pageContent.frame.height) did not reserve omnibar height \(barHeight) (want \(expectedHeight))")

        // Attaching the real NewTabOmnibarRow before coverMove keeps the exact same height and avoids a resize wait.
        view.attachOmnibarRow(key: "tab-new", machine: nil, services: services)
        view.placeMovedChromiumPage {}
        #expect(!view.movedPageWaits, "attaching NewTabOmnibarRow after reserving its height must not trigger movedPageWaits")
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway)
        #expect(abs(view.pageContent.frame.height - expectedHeight) <= 0.5,
                "omnibar height was double-subtracted after attachOmnibarRow: \(view.pageContent.frame.height) vs \(expectedHeight)")

        // Becoming a chat clears the omnibar inset and restores full height.
        model.hasHandshake = true
        #expect(model.adoptSpareSession("sess-1"))
        view.layoutSubtreeIfNeeded()
        let fullHeight = paneBounds.height + AgentPaneTopBar.chromiumFrameBand
        #expect(abs(view.pageContent.frame.height - fullHeight) <= 0.5)
    }

    // MARK: 4. HibernatedBrowserTab displays cached snapshot in-pane

    @Test func hibernatedBrowserTabDisplaysCachedSnapshotWhenPresent() throws {
        _ = NSApplication.shared
        let image = try Self.makeSampleImage()
        let state = BrowserTabState(url: URL(string: "https://example.com/"), title: "Example")

        // Immediate snapshot available at init.
        let immediate = HibernatedBrowserTab(id: .random(), engine: .cef, profile: .default, state: state,
                                             favicon: nil, restoreState: .chromium(""), snapshot: { image })
        #expect(Self.visibleImageViews(in: immediate.contentView).count == 1)
        immediate.setContentVisible(false)
        #expect(Self.visibleImageViews(in: immediate.contentView).isEmpty, "hiding drops decoded image reference")
        immediate.setContentVisible(true)
        #expect(Self.visibleImageViews(in: immediate.contentView).count == 1)

        // Lazily populated snapshot (mirrors `BrowserHibernation.release` inserting into `snapshots` after init).
        var stored: CGImage?
        let lazy = HibernatedBrowserTab(id: .random(), engine: .cef, profile: .default, state: state,
                                        favicon: nil, restoreState: .chromium(""), snapshot: { stored })
        #expect(Self.visibleImageViews(in: lazy.contentView).isEmpty)
        stored = image
        let window = ShownCmuxWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        window.contentView?.addSubview(lazy.contentView)
        #expect(Self.visibleImageViews(in: lazy.contentView).count == 1, "entering a window loads the stored snapshot")
        lazy.contentView.isHidden = true
        #expect(Self.visibleImageViews(in: lazy.contentView).isEmpty, "hiding via isHidden releases cached snapshot")
        lazy.contentView.isHidden = false
        #expect(Self.visibleImageViews(in: lazy.contentView).count == 1, "unhiding refreshes cached snapshot")

        let hiddenAncestor = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        hiddenAncestor.isHidden = true
        window.contentView?.addSubview(hiddenAncestor)
        lazy.contentView.removeFromSuperview()
        hiddenAncestor.addSubview(lazy.contentView)
        #expect(Self.visibleImageViews(in: lazy.contentView).isEmpty, "entering a window under a hidden ancestor stays cleared")
        lazy.setContentVisible(true)
        #expect(Self.visibleImageViews(in: lazy.contentView).isEmpty, "refresh while ancestor is hidden keeps snapshot cleared")
        hiddenAncestor.isHidden = false
        #expect(Self.visibleImageViews(in: lazy.contentView).count == 1, "unhiding ancestor refreshes cached snapshot")
        hiddenAncestor.isHidden = true
        #expect(Self.visibleImageViews(in: lazy.contentView).isEmpty, "hiding ancestor releases cached snapshot")
    }

    // MARK: 5. In-tree Cmd+W post-close pendingFocus retry on already-loaded tab

    @Test func inTreePendingFocusRetriesOnPageShownAndSubviewAttachForLoadedTab() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil); ShimSpy.active = nil }
        let (runtime, _, root) = try Self.makeRuntime()
        defer { try? FileManager.default.removeItem(at: root) }
        let window = ShownCmuxWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let content = try #require(window.contentView)

        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-cmdw"), profile: .default), runtime: runtime)
        let tabA = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tabA.keyWindows = CEFKeyWindows(keyWindow: { [weak window] in window }, makeKey: { _ in })
        tabA.contentView.frame = content.bounds
        host.add(tabA)
        host.ensureCreated(tabA)
        let request = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: 21, request: request, window: 1))
        tabA.hasDocument = true

        let contentsB = KeyView(frame: content.bounds)
        let contentsA = KeyView(frame: content.bounds)
        let widgetA = KeyView(frame: content.bounds)
        contentsA.addSubview(widgetA)
        var currentActive: Int32 = 22
        var scheduled: [@MainActor @Sendable () -> Void] = []
        host.hostView.inTree.schedule = { scheduled.append($0) }
        let calls = CEFInTreeCalls(setInTreeHosting: { browser, container in
            guard let container else {
                contentsA.removeFromSuperview(); contentsB.removeFromSuperview(); return nil
            }
            let view = browser == 21 && currentActive == 21 ? contentsA : contentsB
            if view.superview !== container {
                contentsA.removeFromSuperview(); contentsB.removeFromSuperview()
                view.frame = container.bounds
                container.addSubview(view, positioned: .below, relativeTo: nil)
            }
            return view
        }, contentView: { browser in browser == 21 ? widgetA : nil })

        content.addSubview(tabA.contentView)
        #expect(host.hostView.inTree.pageWindowCreated(browser: 22, calls: calls))
        for block in scheduled { block() }
        scheduled.removeAll()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try #require(tabA.canTakeKeys)

        // Simulate Cmd+W swap cover: container holds closing tab B's view, not already-loaded tab A's.
        let container = try #require(host.hostView.inTree.container)
        container.cover(contentsB)
        tabA.setFocused(true)
        #expect(tabA.pendingFocus, "focus ask must be retained when tab A's view is not yet uncovered in container")
        #expect(window.firstResponder !== widgetA)

        // Scenario 1: pageShown runs after Chromium switches to already-loaded tab A (no documentArrived).
        currentActive = 21
        contentsB.removeFromSuperview()
        host.hostView.inTree.pageShown(browser: 21)
        #expect(window.firstResponder === widgetA, "pageShown must retry pendingFocus for an already-loaded in-tree tab")
        #expect(!tabA.pendingFocus)

        // Scenario 2: pendingFocus retries after Chromium's -inTreeAdopt addSubview unwinds (no synchronous SetFocus re-entrancy).
        _ = window.makeFirstResponder(nil)
        contentsA.removeFromSuperview()
        container.addSubview(contentsB)
        container.cover(contentsB)
        tabA.setFocused(true)
        try #require(tabA.pendingFocus)
        scheduled.removeAll()
        container.addSubview(contentsA, positioned: NSWindow.OrderingMode.below, relativeTo: nil as NSView?)
        #expect(window.firstResponder !== widgetA, "subview attach must not synchronously re-enter SetFocus inside Chromium addSubview")
        for block in scheduled { block() }
        scheduled.removeAll()
        #expect(window.firstResponder === widgetA, "scheduled focus retry must grant pendingFocus once addSubview unwinds")
        #expect(!tabA.pendingFocus)

        // Scenario 3: CEFPaneHost.present sets visibleTab BEFORE didPresent invokes onAttached.
        _ = window.makeFirstResponder(nil)
        host.conceal(tabA)
        try #require(host.visibleTab == nil)
        container.cover(contentsB)
        try #require(container.isHidden)
        var visibleDuringOnAttached: [Bool] = []
        let origOnAttached = host.hostView.inTree.onAttached
        defer { host.hostView.inTree.onAttached = origOnAttached }
        host.hostView.inTree.onAttached = {
            visibleDuringOnAttached.append(host.visibleTab === tabA)
            origOnAttached?()
        }
        host.present(tabA, in: tabA.contentView)
        #expect(!visibleDuringOnAttached.isEmpty && visibleDuringOnAttached.allSatisfy { $0 },
                "didPresent must invoke onAttached after visibleTab is updated to the presented tab")
    }

    // MARK: 6. Tab switch ordering (thaw & setContentVisible before tabActivate + warm switch + pump)

    @Test func browserTabSwitchThawsAndShowsBeforeActivating() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let hibernation = BrowserHibernation(cache: services.cache, memoryPressure: MemoryPressureEvents(source: ManualMemoryPressureSource()),
                                             lowPower: LowPowerMode(enabled: false))
        services.cache.hibernation = hibernation
        hibernation.apply(BrowserHibernationSetting(mode: .off, freezeSeconds: 0.02, neighborRadius: 0, wakesOnHover: false))
        hibernation.start()

        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-sw","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let paneSnap = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [
            TabSnapshot(surface: SurfaceID(rawValue: 1), tabResourceID: ResourceID(rawValue: "tab_a"), kind: .browser, url: "https://a.example/", browserRenderer: "frontend", browserEngine: "cef"),
            TabSnapshot(surface: SurfaceID(rawValue: 2), tabResourceID: ResourceID(rawValue: "tab_mid"), kind: .browser, url: "https://mid.example/", browserRenderer: "frontend", browserEngine: "cef"),
            TabSnapshot(surface: SurfaceID(rawValue: 3), tabResourceID: ResourceID(rawValue: "tab_b"), kind: .browser, url: "https://b.example/", browserRenderer: "frontend", browserEngine: "cef"),
        ])
        var tree = DaemonTree(registryID: "s-sw", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "sw-ws"), name: "sw",
                              screens: [ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(paneSnap.id), panes: [paneSnap])]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-sw", workspaceKey: WorkspaceKey(rawValue: "sw-ws"), index: 0)])
        store.apply(snapshot: tree)

        let tabA = RecordingBrowserTab(id: "tab_a", url: "https://a.example/")
        let tabMid = RecordingBrowserTab(id: "tab_mid", url: "https://mid.example/")
        let tabB = RecordingBrowserTab(id: "tab_b", url: "https://b.example/")
        services.cache.install(tabA, for: "tab_a")
        services.cache.install(tabMid, for: "tab_mid")
        services.cache.install(tabB, for: "tab_b")

        let controller = try #require(services.windows.openWindow(workspaces: ["sw-ws"], frame: CGRect(x: 100, y: 100, width: 900, height: 600)))
        defer {
            controller.teardown()
            controller.window?.close()
            for key in ["tab_a", "tab_mid", "tab_b"] { services.cache.release(key) }
        }
        for _ in 0..<200 where controller.workspaceContent?.panes.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        let pane = try #require(controller.workspaceContent?.panes.values.first)

        // Show tabB first, then switch to tabA so tabB hides and freezes (separated by tabMid so not a neighbor).
        pane.select(TabID("tab_b"))
        pane.showSelected()
        pane.select(TabID("tab_a"))
        pane.showSelected()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !hibernation.frozen.contains("tab_b"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(hibernation.frozen.contains("tab_b"), "tab_b did not freeze in fixture")

        tabB.events.removeAll()
        pane.select(TabID("tab_b"))
        pane.showSelected()

        let thawIndex = try #require(tabB.events.firstIndex(of: "thaw"), "expected thaw on switch: \(tabB.events)")
        let visibleIndex = try #require(tabB.events.firstIndex(of: "visible(true)"), "expected visible(true) on switch: \(tabB.events)")
        let shownIndex = try #require(tabB.events.firstIndex(of: "shown:visible=true"), "expected shown while already visible: \(tabB.events)")
        #expect(thawIndex < visibleIndex && visibleIndex < shownIndex, "expected thaw -> visible(true) -> bind/shown, got \(tabB.events)")
    }

    @Test func cefTabSwitchActivatesVisibleWithoutDetachOrLeaveCaptureAndPumpsWhenDue() throws {
        InTreePages.shared.setForTesting(requested: false)
        defer { InTreePages.shared.setForTesting(requested: nil); ShimSpy.active = nil }
        let (runtime, spy, root) = try Self.makeRuntime(forkAPI: 29)
        defer { try? FileManager.default.removeItem(at: root) }

        final class PumpProbe {
            var now: TimeInterval = 10
            var workRuns = 0
            var reentrantRan = false
            var sawHiddenDuringActivate: Bool?
        }
        let probe = PumpProbe()
        let pump = CEFMessagePump(work: { probe.workRuns += 1 }, safetyNet: .none, timer: FakePumpTimer(), clock: { probe.now })
        pump.start()
        defer { pump.stop() }
        // Drain start()'s immediate request.
        #expect(pump.runIfDue())
        #expect(probe.workRuns == 1)
        #expect(!pump.runIfDue(), "nothing due after drain")
        // Verify re-entrancy guard inside a running pass.
        var nestedPump: CEFMessagePump?
        let guarded = CEFMessagePump(work: {
            probe.reentrantRan = nestedPump?.runIfDue() ?? false
        }, safetyNet: .none, timer: FakePumpTimer(), clock: { probe.now })
        nestedPump = guarded
        guarded.start()
        defer { guarded.stop() }
        #expect(guarded.runIfDue())
        #expect(!probe.reentrantRan, "runIfDue must never re-enter inside a pump pass")

        runtime.pump = pump
        let window = ShownCmuxWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let rootView = try #require(window.contentView)
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-cef-sw"), profile: .default), runtime: runtime)
        let tabA = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        let tabB = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tabA.contentView.frame = rootView.bounds
        tabB.contentView.frame = rootView.bounds
        host.add(tabA)
        host.ensureCreated(tabA)
        let req = try #require(runtime.pendingWindows.keys.first)
        runtime.handle(.afterCreated(browser: 101, request: req, window: 1))
        spy.onTabAdd = { _ in 102 }
        host.add(tabB)
        host.ensureCreated(tabB)
        try #require(tabB.browserID == 102)
        #expect(!tabA.picturesAtHide && !tabB.picturesAtHide, "CEFTab must skip main-thread JPEG leave screenshots")
        #expect(CEFHiddenPageTrim.level == "moderate")

        rootView.addSubview(tabA.contentView)
        tabA.setContentVisible(true)
        tabB.setContentVisible(false)
        var detachCalls: [Bool] = []
        var layerBlocks: [@MainActor @Sendable () -> Void] = []
        let hosting = host.hostView.layerHosting
        hosting.schedule = { layerBlocks.append($0) }
        hosting.pageWindowCreated(browser: 101, fork: CEFLayerHosting.Fork(
            setLayerHosting: { _, on in on ? 7 : 0 },
            setResizeSync: { _, _ in true },
            setDetachedHosting: { _, detached in detachCalls.append(detached); return true }
        ))
        for block in layerBlocks { block() }
        try #require(hosting.page != nil && !hosting.holdsFirstFrame())
        detachCalls.removeAll()

        spy.onActivate = { _ in
            MainActor.assumeIsolated { // main-proof: tabActivate shim is invoked synchronously from CEFPaneHost.showBrowser on @MainActor
                probe.sawHiddenDuringActivate = host.hostView.isHidden || tabB.isContentHidden
                probe.now += 0.001
                pump.request(milliseconds: 0)
            }
        }
        let runsBefore = probe.workRuns
        // Same-turn warm switch: reveal tabB before binding its view (matches fixed PaneController.showSelected order).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tabA.setContentVisible(false)
        tabB.setContentVisible(true)
        tabA.contentView.isHidden = true
        rootView.addSubview(tabB.contentView)
        #expect(probe.workRuns == runsBefore, "showBrowser must not pump synchronously inside tabActivate / open CATransaction")
        CATransaction.commit()
        #expect(probe.workRuns == runsBefore, "deferred pump pass must wait until the current stack unwinds to the run loop")

        #expect(probe.sawHiddenDuringActivate == false, "tabActivate ran while hostView or tabB was hidden")
        #expect(detachCalls.isEmpty && !hosting.holdsFirstFrame(), "warm same-pane switch must not detach the live hosted window")
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        #expect(probe.workRuns == runsBefore + 1, "tabActivate with due CEF work should run one bounded pump pass when the run-loop turn drains")
    }

    @Test func cefMessagePumpRunIfDueRepublishesGateAndScheduleCoalesces() {
        final class PumpClock { var now: TimeInterval = 10; var runs = 0; var reRequest = false }
        let state = PumpClock()
        weak var pumpRef: CEFMessagePump?
        let pump = CEFMessagePump(work: {
            state.runs += 1
            if state.reRequest { state.reRequest = false; pumpRef?.request(milliseconds: 0) }
        }, safetyNet: .none, timer: FakePumpTimer(), clock: { state.now })
        pumpRef = pump; pump.start(); defer { pump.stop() }
        #expect(pump.runIfDue() && state.runs == 1)

        // Future deadline: returning false/nil after mergeKeptRequests() must republish gate.
        pump.request(milliseconds: 50)
        let nowNanos = UInt64(state.now * 1e9)
        #expect(!pump.gate.admit(delayMilliseconds: 100, nowNanos: nowNanos))
        #expect(!pump.runIfDue())
        #expect(!pump.gate.admit(delayMilliseconds: 100, nowNanos: nowNanos), "runIfDue must republish gate deadline when returning false")
        #expect(pump.runIfDueAtStep() == nil)
        #expect(!pump.gate.admit(delayMilliseconds: 100, nowNanos: nowNanos), "runIfDueAtStep must republish gate deadline when returning nil")

        // Single-flight scheduleRunIfDue() coalesces repeated calls in the same run-loop turn.
        state.reRequest = true; pump.request(milliseconds: 0)
        let before = state.runs
        pump.scheduleRunIfDue(); pump.scheduleRunIfDue()
        #expect(state.runs == before, "scheduleRunIfDue must not execute synchronously")
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        #expect(state.runs == before + 1, "repeated scheduleRunIfDue calls in one turn must coalesce into one pass")
    }

    // MARK: 7. Explicit state-machine follow-ups (warmNative !held + CEFInTreeHosting.Phase)

    @Test func warmNativeIsNoOpWhilePoolIsHeldEmpty() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let dir = FileManager.default.temporaryDirectory.appending(path: "native-hold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "cmux.json")
        try Data(#"{"tabs":{"nativeNewTabPage":true}}"#.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        let window = ShownCmuxWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
        defer { services.newTabSpares.dropAll(); window.closeAfterTest() }
        services.newTabSpares.retarget(window)
        services.newTabSpares.holdEmpty()
        services.newTabSpares.warmNative()
        #expect(services.newTabSpares.nativeSpare == nil, "warmNative must not allocate while pool is held empty")
        services.newTabSpares.endHold()
        services.newTabSpares.warmNative()
        #expect(services.newTabSpares.nativeSpare != nil)
    }

    @Test func inTreeHostingPhaseLabelTransitionsCleanly() {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        var blocks: [@MainActor @Sendable () -> Void] = []
        let drain = { let due = blocks; blocks.removeAll(); due.forEach { $0() } }
        let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let hosting = CEFInTreeHosting(schedule: { blocks.append($0) })
        hosting.view = host
        #expect(hosting.phaseLabel == "idle")
        hosting.isAllowed = false; #expect(hosting.phaseLabel == "disabled")
        hosting.isAllowed = true; #expect(hosting.phaseLabel == "idle")
        let refuse = CEFInTreeCalls(setInTreeHosting: { _, _ in nil }, contentView: { _ in nil })
        #expect(hosting.pageWindowCreated(browser: 31, calls: refuse) && hosting.phaseLabel == "scheduled")
        drain(); #expect(hosting.phaseLabel == "retryArmed" && hosting.holdsPageWindow && !hosting.fellBack)
        drain(); #expect(hosting.phaseLabel == "fellBack" && hosting.fellBack && !hosting.holdsPageWindow)
        let page = KeyView()
        let accept = CEFInTreeCalls(setInTreeHosting: { _, c in c.map { $0.addSubview(page); return page } }, contentView: { _ in nil })
        #expect(hosting.pageWindowCreated(browser: 32, calls: accept) && hosting.phaseLabel == "scheduled")
        drain(); #expect(hosting.phaseLabel == "attached" && hosting.isInTree && !hosting.fellBack)
        hosting.stop(); #expect(hosting.phaseLabel == "idle" && !hosting.isInTree && !hosting.holdsPageWindow)
    }

    @Test func inTreeWindowBrowsersChangedEmptyResetsWithoutTearingDownDestination() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        var blocks: [@MainActor @Sendable () -> Void] = []
        let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let hosting = CEFInTreeHosting(schedule: { blocks.append($0) })
        hosting.view = host
        let page = KeyView()
        var setCalls: [(browser: Int32, detached: Bool)] = []
        let calls = CEFInTreeCalls(setInTreeHosting: { browser, container in
            setCalls.append((browser, container == nil))
            guard let container else { page.removeFromSuperview(); return nil }
            container.addSubview(page)
            return page
        }, contentView: { _ in nil })

        #expect(hosting.pageWindowCreated(browser: 41, calls: calls))
        blocks.forEach { $0() }
        try #require(hosting.isInTree)
        let container = try #require(hosting.container)
        container.cover(page)
        try #require(container.isHidden)

        setCalls.removeAll()
        hosting.windowBrowsersChanged([])
        #expect(hosting.phaseLabel == "idle" && !hosting.isInTree && !hosting.holdsPageWindow)
        #expect(!container.isHidden, "resetting phase to .idle must still clear any active cover")
        #expect(setCalls.isEmpty, "windowBrowsersChanged([]) must not call setInTreeHosting(browser, nil) on a moved tab's destination window")

        // A subsequent stop() (as CEFPaneHost.removed runs when tabs become empty) must stay a no-op too.
        hosting.stop()
        #expect(setCalls.isEmpty)
    }
}
