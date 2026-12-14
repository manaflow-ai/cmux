import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Faster-than-real-time deterministic Chromium / CEF benchmark harness.
///
/// Exercises real `CEFRuntime`, `CEFPaneHost`, `CEFSpareWindow`, `CEFTab`, `CEFHostView`,
/// `CEFHostGeometry`, `CEFClipShape`, and `CEFPumpSchedule` against an in-process instrumented
/// shim spy (`FTRTBenchSpy`) and virtualized `ManualClock` (zero real wall-clock sleeps).
/// Completes minutes of simulated browser activity in < 2 seconds and emits both a summary table
/// (`CEF-FTRT-TABLE`) and machine-readable JSON (`CEF-FTRT-JSON`) for fast before/after iteration.
///
/// Run:
///   swift test --filter CEFFasterThanRealTimeBench
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesOff) struct CEFFasterThanRealTimeBench {
    private typealias Fix = FTRTBenchFixture

    private static func runGeometryMotion120Hz() -> Fix.GeometryMotionReport {
        _ = NSApplication.shared
        let window = Fix.OccludingWindow(contentRect: CGRect(x: 0, y: 0, width: 1600, height: 1000),
                                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        window.contentView = content
        window.occluders = [
            CGRect(x: 396, y: 0, width: 8, height: 1000),
            CGRect(x: 796, y: 0, width: 8, height: 1000),
            CGRect(x: 1196, y: 0, width: 8, height: 1000),
            CGRect(x: 0, y: 496, width: 1600, height: 8),
        ]
        var visiblePages: [CEFHostView] = []
        var observers: [any NSObjectProtocol] = []
        defer {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            window.closeAfterTest()
        }
        for idx in 0..<8 {
            let paneFrame = CGRect(x: CGFloat(idx % 4) * 400, y: CGFloat(idx / 4) * 500, width: 396, height: 496)
            let (root, leaf) = Fix.buildNestedContainer(frame: paneFrame, depth: 4)
            content.addSubview(root)
            let page = CEFHostView(frame: leaf.bounds)
            leaf.addSubview(page)
            visiblePages.append(page)
            // Simulate Chromium fork CmuxParentViewTracker reading occlusion + clip synchronously on geometry posts.
            // global-notice-allow: observes CmuxParentViewGeometryDidChange for this test's own CEFHostView
            let token = NotificationCenter.default.addObserver(forName: CEFHostView.geometryDidChange, object: page, queue: nil) { _ in
                MainActor.assumeIsolated {
                    _ = page.cmuxOcclusionRects()
                    _ = page.cmuxClipPath()
                }
            }
            observers.append(token)
        }
        let hiddenWorkspace = NSView(frame: content.bounds)
        hiddenWorkspace.isHidden = true
        content.addSubview(hiddenWorkspace)
        var hiddenPages: [CEFHostView] = []
        for idx in 0..<24 {
            let page = CEFHostView(frame: CGRect(x: CGFloat(idx % 4) * 400, y: 0, width: 396, height: 496))
            hiddenWorkspace.addSubview(page)
            hiddenPages.append(page)
        }
        for page in visiblePages + hiddenPages {
            _ = page.cmuxOcclusionRects()
            _ = page.cmuxClipPath()
        }
        // global-notice-allow: posts to this test's own window
        NotificationCenter.default.post(name: Notification.Name.browserChildWindowPagesNeedUpdate, object: window,
                                        userInfo: [browserPagesGeometryOnlyKey: true])

        let frames = 120
        let before = CEFHostView.trackerStats
        var samplesUs: [Double] = []
        samplesUs.reserveCapacity(frames)
        let suiteStart = DispatchTime.now().uptimeNanoseconds
        for step in 0..<frames {
            let delta: CGFloat = step % 2 == 0 ? 4 : -4
            visiblePages[0].frame.size.width += delta
            visiblePages[1].frame.origin.x += delta
            visiblePages[1].frame.size.width -= delta
            let t0 = DispatchTime.now().uptimeNanoseconds
            // global-notice-allow: posts to this test's own window
            NotificationCenter.default.post(name: Notification.Name.browserChildWindowPagesNeedUpdate, object: window,
                                            userInfo: [browserPagesGeometryOnlyKey: true])
            samplesUs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000)
        }
        let totalNs = DispatchTime.now().uptimeNanoseconds - suiteStart
        let after = CEFHostView.trackerStats
        return Fix.GeometryMotionReport(
            frames: frames, visible_panes: visiblePages.count, moved_panes_per_frame: 2,
            hidden_workspace_panes: hiddenPages.count,
            timing: Fix.Percentiles(samplesUs: samplesUs, totalNs: totalNs),
            geometry_builds: after.geometryBuilds - before.geometryBuilds,
            placement_keys: after.placementKeys - before.placementKeys,
            geometry_posts: after.geometryPosts - before.geometryPosts,
            geometry_skips: after.geometrySkips - before.geometrySkips,
            occlusion_reads: after.occlusionReads - before.occlusionReads,
            occlusion_builds: after.occlusionBuilds - before.occlusionBuilds,
            occlusion_hits: after.occlusionHits - before.occlusionHits,
            clip_reads: after.clipReads - before.clipReads,
            clip_builds: after.clipBuilds - before.clipBuilds,
            clip_hits: after.clipHits - before.clipHits
        )
    }

    private static func runTabSwitchStorm() throws -> Fix.TabSwitchReport {
        _ = NSApplication.shared
        let (runtime, root) = try Fix.makeRuntime()
        defer { Fix.tearDown(runtime, root) }

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let stage = NSView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        window.contentView = stage
        defer { window.closeAfterTest() }

        let host = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: "bench-switch"), profile: .default))
        host.endOfTurn = { $0() }

        func makeLiveTab(url: String, seeThrough: Bool, firstWindow: Bool) throws -> CEFTab {
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            tab.pageSeeThrough = seeThrough
            tab.load(URL(string: url)!)
            tab.container.frame = stage.bounds
            stage.addSubview(tab.container)
            host.add(tab)
            host.present(tab, in: tab.container)
            host.createDeferred()
            if firstWindow {
                let req = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
                FTRTBenchSpy.windows[10] = 1
                runtime.handle(.afterCreated(browser: 10, request: req, window: 1))
            }
            if !seeThrough { tab.reachedFirstRealPage(); tab.documentDidSettle() }
            return tab
        }

        let tabs = [
            try makeLiveTab(url: "https://github.com/manaflow-ai/cmux", seeThrough: false, firstWindow: true),
            try makeLiveTab(url: "cmux-page://cmux.agent/", seeThrough: true, firstWindow: false),
            try makeLiveTab(url: "https://docs.swift.org/", seeThrough: false, firstWindow: false),
            try makeLiveTab(url: "cmux-page://cmux.settings/", seeThrough: true, firstWindow: false),
        ]
        for tab in tabs { tab.container.isHidden = true }
        tabs[0].container.isHidden = false
        tabs[0].contentDidAppear(in: tabs[0].container)

        FTRTBenchSpy.clearCounts()
        let beforePosts = CEFHostView.trackerStats.geometryPosts
        let switches = 200
        var samplesUs: [Double] = []
        samplesUs.reserveCapacity(switches)
        let tStart = DispatchTime.now().uptimeNanoseconds
        for i in 0..<switches {
            let prev = tabs[i % tabs.count]
            let next = tabs[(i + 1) % tabs.count]
            let t0 = DispatchTime.now().uptimeNanoseconds
            // AppKit hide/unhide drives CEFTabContentView.viewDidHide() and viewDidUnhide()
            // -> pageThemeDidChange() + contentDidAppear() + present() + showBrowser() + layoutContent().
            prev.container.isHidden = true
            next.container.isHidden = false
            samplesUs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000)
        }
        let totalNs = DispatchTime.now().uptimeNanoseconds - tStart
        return Fix.TabSwitchReport(
            switches: switches,
            timing: Fix.Percentiles(samplesUs: samplesUs, totalNs: totalNs),
            shim_tab_activate: FTRTBenchSpy.activateCalls,
            shim_bg_color: FTRTBenchSpy.bgColorCalls,
            shim_transparent_bg: FTRTBenchSpy.transparentCalls,
            shim_color_scheme: FTRTBenchSpy.colorSchemeCalls,
            geometry_posts: CEFHostView.trackerStats.geometryPosts - beforePosts
        )
    }

    private static func runSpareWindowAndNewTabBurst() throws -> Fix.SpareBurstReport {
        let clock = ManualClock()
        let (runtime, root) = try Fix.makeRuntime(clock: clock)
        defer { Fix.tearDown(runtime, root) }

        var nextWin: Int32 = 100
        var nextPlaceholder: Int32 = 1000
        func replenishSpare() {
            if runtime.spareWindow.host == nil, runtime.spareWindow.prepare(runtime: runtime),
               let spare = runtime.spareWindow.host,
               let req = runtime.pendingWindows.first(where: { $0.value === spare })?.key {
                let b = nextPlaceholder; nextPlaceholder += 1
                let w = nextWin; nextWin += 1
                FTRTBenchSpy.windows[b] = w
                runtime.handle(.afterCreated(browser: b, request: req, window: w))
            }
            if runtime.spareWindow.page == nil { _ = runtime.spareWindow.prepare(runtime: runtime) }
        }

        let primaryPane = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-primary"), profile: .default))
        primaryPane.endOfTurn = { $0() }
        let primaryContainer = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let seedTab = CEFTab(id: .random(), profile: .default, host: primaryPane, runtime: runtime)
        primaryPane.add(seedTab)
        primaryPane.present(seedTab, in: primaryContainer)
        primaryPane.createDeferred()
        if let req = runtime.pendingWindows.first(where: { $0.value === primaryPane })?.key {
            FTRTBenchSpy.windows[10] = 1
            runtime.handle(.afterCreated(browser: 10, request: req, window: 1))
        }
        replenishSpare()
        FTRTBenchSpy.clearCounts()

        var spareWindowHits = 0
        var wastedWindowCreates = 0
        let startPagesTaken = runtime.spareWindow.pagesTaken
        let opens = 40
        var samplesUs: [Double] = []
        samplesUs.reserveCapacity(opens)
        var virtualSeconds = 0.0
        let tStart = DispatchTime.now().uptimeNanoseconds

        for i in 0..<opens {
            let t0 = DispatchTime.now().uptimeNanoseconds
            if i % 4 == 0 {
                let hadSpare = runtime.spareWindow.host != nil
                let pane = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: "pane-\(i)"), profile: .default))
                pane.endOfTurn = { $0() }
                let container = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
                let tab = CEFTab(id: .random(), profile: .default, host: pane, runtime: runtime)
                tab.load(URL(string: "https://example.com/pane/\(i)")!)
                pane.add(tab)
                pane.present(tab, in: container)
                pane.createDeferred()
                if hadSpare, pane.isLive {
                    spareWindowHits += 1
                } else if let req = runtime.pendingWindows.first(where: { $0.value === pane })?.key {
                    wastedWindowCreates += 1
                    let b = nextPlaceholder; nextPlaceholder += 1
                    let w = nextWin; nextWin += 1
                    FTRTBenchSpy.windows[b] = w
                    runtime.handle(.afterCreated(browser: b, request: req, window: w))
                }
            } else {
                let tab = CEFTab(id: .random(), profile: .default, host: primaryPane, runtime: runtime)
                tab.load(URL(string: "https://example.com/tab/\(i)")!)
                primaryPane.add(tab)
                primaryPane.present(tab, in: primaryContainer)
                primaryPane.createDeferred()
            }
            samplesUs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000)
            if i % 2 == 0 {
                clock.advance(by: .seconds(1))
                virtualSeconds += 1.0
                replenishSpare()
            }
        }
        let totalNs = DispatchTime.now().uptimeNanoseconds - tStart
        let sparePageHits = runtime.spareWindow.pagesTaken - startPagesTaken
        let hitRate = ((Double(spareWindowHits + sparePageHits) / Double(opens)) * 1000).rounded() / 10
        return Fix.SpareBurstReport(
            opens: opens, timing: Fix.Percentiles(samplesUs: samplesUs, totalNs: totalNs),
            spare_window_hits: spareWindowHits, spare_page_hits: sparePageHits,
            spare_hit_rate_pct: hitRate, wasted_window_creates: wastedWindowCreates,
            shim_create_window: FTRTBenchSpy.createWindowCalls, shim_tab_add: FTRTBenchSpy.tabAddCalls,
            shim_tab_move: FTRTBenchSpy.tabMoveCalls, shim_bg_color: FTRTBenchSpy.bgColorCalls,
            shim_transparent_bg: FTRTBenchSpy.transparentCalls, virtual_seconds: virtualSeconds
        )
    }

    private static func runScale200TabsChurn() async throws -> Fix.Scale200Report {
        let clock = ManualClock()
        let (runtime, root) = try Fix.makeRuntime(clock: clock)
        defer { Fix.tearDown(runtime, root) }

        let pageProfile = BrowserProfileID(rawValue: UUID())
        runtime.usePageSpareWindow(profile: pageProfile)
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700))

        _ = runtime.spareWindow.prepare(runtime: runtime)
        if let spare = runtime.spareWindow.host, let req = runtime.pendingWindows.first(where: { $0.value === spare })?.key {
            FTRTBenchSpy.windows[20] = 2
            runtime.handle(.afterCreated(browser: 20, request: req, window: 2))
        }
        FTRTBenchSpy.clearCounts()

        let cmuxCount = 150, webCount = 50, total = cmuxCount + webCount
        var allTabs: [CEFTab] = [], allBrowsers: [Int32] = []
        allTabs.reserveCapacity(total); allBrowsers.reserveCapacity(total)

        let webHost = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: "scale-web"), profile: .default))
        webHost.endOfTurn = { $0() }; webHost.window = .live(window: 10)
        let pageHost = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: "scale-pages"), profile: pageProfile, offTheRecord: true))
        pageHost.endOfTurn = { $0() }; pageHost.window = .live(window: 11)

        let t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0..<cmuxCount {
            let browser = Int32(5000 + i)
            FTRTBenchSpy.windows[browser] = 11
            let tab = CEFTab(id: .random(), profile: pageProfile, host: pageHost, runtime: runtime)
            tab.pageSeeThrough = true
            tab.load(URL(string: "cmux-page://cmux.agent/\(i)")!)
            pageHost.add(tab)
            runtime.register(tab, browser: browser)
            allTabs.append(tab); allBrowsers.append(browser)
        }
        for i in 0..<webCount {
            let browser = Int32(6000 + i)
            FTRTBenchSpy.windows[browser] = 10
            let tab = CEFTab(id: .random(), profile: .default, host: webHost, runtime: runtime)
            tab.load(URL(string: "https://site-\(i).example/")!)
            webHost.add(tab)
            runtime.register(tab, browser: browser)
            allTabs.append(tab); allBrowsers.append(browser)
        }
        let tRegEnd = DispatchTime.now().uptimeNanoseconds

        for i in 0..<50 {
            let tab = allTabs[(cmuxCount + i) % total]
            webHost.present(tab, in: container)
            tab.pageThemeDidChange()
        }
        let tSwitchEnd = DispatchTime.now().uptimeNanoseconds

        for browser in allBrowsers.reversed() { runtime.handle(.beforeClose(browser: browser)) }
        let tCloseEnd = DispatchTime.now().uptimeNanoseconds

        try await clock.waitForSleeper()
        clock.advance(by: CEFSpareWindow.releaseQuiet)
        for _ in 0..<20 where runtime.spareWindow.releaseState != "released" { await Task.yield() }

        func ms(_ ns: UInt64) -> Double { ((Double(ns) / 1_000_000) * 100).rounded() / 100 }
        return Fix.Scale200Report(
            total_tabs: total, cmux_pages: cmuxCount, web_tabs: webCount,
            register_200_ms: ms(tRegEnd - t0), switch_50_ms: ms(tSwitchEnd - tRegEnd),
            close_200_ms: ms(tCloseEnd - tSwitchEnd), total_ms: ms(tCloseEnd - t0),
            shim_bg_color: FTRTBenchSpy.bgColorCalls, shim_transparent_bg: FTRTBenchSpy.transparentCalls,
            shim_total_calls: FTRTBenchSpy.totalCalls,
            spare_released_after_virtual_60s: runtime.spareWindow.releaseState == "released"
        )
    }

    private static func runPumpVirtualTimeline() -> Fix.PumpTimelineReport {
        var schedule = CEFPumpSchedule(safetyNet: CEFPumpSchedule.safetyNet(forkAPIVersion: 35))
        let virtualDuration: TimeInterval = 600
        var now: TimeInterval = 0, workPasses = 0, idleWakes = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        var nextBurst: TimeInterval = 0
        while now < virtualDuration {
            if now >= nextBurst {
                for _ in 0..<40 {
                    schedule.request(milliseconds: 0, now: now)
                    if schedule.beginWork(now: now) {
                        workPasses += 1; now += 0.0015; schedule.endWork(now: now, elapsed: 0.0015)
                    }
                    now += 0.008
                }
                nextBurst += 60.0
                schedule.request(milliseconds: 5_000, now: now)
            } else if let wake = schedule.nextWake, wake.deadline.isFinite {
                now = max(now, wake.deadline)
                if schedule.beginWork(now: now) {
                    workPasses += 1; idleWakes += 1; now += 0.0002; schedule.endWork(now: now, elapsed: 0.0002)
                }
                if now + 5.0 < virtualDuration { schedule.request(milliseconds: 5_000, now: now) }
            } else {
                now = min(nextBurst, virtualDuration)
            }
        }
        let realNs = max(DispatchTime.now().uptimeNanoseconds - t0, 1)
        return Fix.PumpTimelineReport(
            virtual_seconds: virtualDuration,
            real_ms: ((Double(realNs) / 1_000_000) * 1000).rounded() / 1000,
            speedup_x: (virtualDuration / (Double(realNs) / 1_000_000_000)).rounded(),
            work_passes: workPasses,
            idle_wakes_per_min: ((Double(idleWakes) / (virtualDuration / 60.0)) * 10).rounded() / 10
        )
    }

    @Test func runFasterThanRealTimeSuite() async throws {
        let suiteStart = DispatchTime.now().uptimeNanoseconds
        let geometry = Self.runGeometryMotion120Hz()
        let switches = try Self.runTabSwitchStorm()
        let spare = try Self.runSpareWindowAndNewTabBurst()
        let scale = try await Self.runScale200TabsChurn()
        let pump = Self.runPumpVirtualTimeline()
        let suiteMs = ((Double(DispatchTime.now().uptimeNanoseconds - suiteStart) / 1_000_000) * 100).rounded() / 100

        let report = Fix.SuiteReport(
            geometry_motion_120hz: geometry, tab_switch_storm: switches,
            spare_window_and_new_tab_burst: spare, scale_200_tabs_churn: scale,
            pump_virtual_timeline: pump, suite_wall_ms: suiteMs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(report), as: UTF8.self)

        print("""
        CEF-FTRT-TABLE
        | Scenario | p50 (us) | p95 (us) | p99 (us) | Total (ms) | Key Counters |
        |---|---:|---:|---:|---:|---|
        | geometry_motion_120hz (120f, 8 vis + 24 hid) | \(geometry.timing.p50_us) | \(geometry.timing.p95_us) | \(geometry.timing.p99_us) | \(geometry.timing.total_ms) | builds=\(geometry.geometry_builds) keys=\(geometry.placement_keys) posts=\(geometry.geometry_posts) occ_builds=\(geometry.occlusion_builds) clip_builds=\(geometry.clip_builds) |
        | tab_switch_storm (200 switches) | \(switches.timing.p50_us) | \(switches.timing.p95_us) | \(switches.timing.p99_us) | \(switches.timing.total_ms) | activate=\(switches.shim_tab_activate) bg=\(switches.shim_bg_color) transp=\(switches.shim_transparent_bg) scheme=\(switches.shim_color_scheme) posts=\(switches.geometry_posts) |
        | spare_window_and_new_tab_burst (40 opens) | \(spare.timing.p50_us) | \(spare.timing.p95_us) | \(spare.timing.p99_us) | \(spare.timing.total_ms) | hit_rate=\(spare.spare_hit_rate_pct)% win_hits=\(spare.spare_window_hits) page_hits=\(spare.spare_page_hits) wasted_win=\(spare.wasted_window_creates) bg=\(spare.shim_bg_color) transp=\(spare.shim_transparent_bg) |
        | scale_200_tabs_churn (150 cmux + 50 web) | - | - | - | \(scale.total_ms) | reg=\(scale.register_200_ms)ms sw=\(scale.switch_50_ms)ms close=\(scale.close_200_ms)ms bg=\(scale.shim_bg_color) transp=\(scale.shim_transparent_bg) total_ipc=\(scale.shim_total_calls) |
        | pump_virtual_timeline (600s virtual) | - | - | - | \(pump.real_ms) | speedup=\(Int(pump.speedup_x))x passes=\(pump.work_passes) idle_wakes/min=\(pump.idle_wakes_per_min) |
        SUITE_WALL_MS=\(suiteMs)
        CEF-FTRT-JSON \(json)
        """)

        // Verify hot-path invariants alongside benchmark metrics.
        #expect(geometry.frames == 120)
        #expect(geometry.geometry_builds == geometry.geometry_posts, "synchronous fork read reuses pagesNeedUpdate geometry (no duplicate build)")
        #expect(switches.shim_tab_activate == 200)
        #expect(switches.shim_bg_color == 0 && switches.shim_transparent_bg == 0, "tab switches must not re-send identical background/transparency shim IPC")
        #expect(spare.spare_window_hits > 0 && spare.spare_page_hits > 0)
        #expect(scale.spare_released_after_virtual_60s)
        #expect(pump.speedup_x > 1_000)
        #expect(suiteMs < 5_000, "faster-than-real-time suite must stay under 5s wall time (took \(suiteMs)ms)")
    }
}
