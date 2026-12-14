import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation

/// Shared fixture, report models, and instrumented stand-in shim for `CEFFasterThanRealTimeBench`.
enum FTRTBenchFixture {
    final class OccludingWindow: NSWindow, BrowserWindowOcclusionProviding {
        var occluders: [CGRect] = []
        var browserOcclusionRectsInWindow: [CGRect] { occluders }
    }

    struct Percentiles: Encodable {
        var p50_us: Double
        var p95_us: Double
        var p99_us: Double
        var total_ms: Double

        init(samplesUs: [Double], totalNs: UInt64) {
            let sorted = samplesUs.sorted()
            func pick(_ p: Double) -> Double {
                guard !sorted.isEmpty else { return 0 }
                let idx = min(sorted.count - 1, Int((p * Double(sorted.count - 1)).rounded()))
                return (sorted[idx] * 10).rounded() / 10
            }
            p50_us = pick(0.50)
            p95_us = pick(0.95)
            p99_us = pick(0.99)
            total_ms = ((Double(totalNs) / 1_000_000) * 100).rounded() / 100
        }
    }

    struct GeometryMotionReport: Encodable {
        var frames: Int
        var visible_panes: Int
        var moved_panes_per_frame: Int
        var hidden_workspace_panes: Int
        var timing: Percentiles
        var geometry_builds: Int
        var placement_keys: Int
        var geometry_posts: Int
        var geometry_skips: Int
        var occlusion_reads: Int
        var occlusion_builds: Int
        var occlusion_hits: Int
        var clip_reads: Int
        var clip_builds: Int
        var clip_hits: Int
    }

    struct TabSwitchReport: Encodable {
        var switches: Int
        var timing: Percentiles
        var shim_tab_activate: Int
        var shim_bg_color: Int
        var shim_transparent_bg: Int
        var shim_color_scheme: Int
        var geometry_posts: Int
    }

    struct SpareBurstReport: Encodable {
        var opens: Int
        var timing: Percentiles
        var spare_window_hits: Int
        var spare_page_hits: Int
        var spare_hit_rate_pct: Double
        var wasted_window_creates: Int
        var shim_create_window: Int
        var shim_tab_add: Int
        var shim_tab_move: Int
        var shim_bg_color: Int
        var shim_transparent_bg: Int
        var virtual_seconds: Double
    }

    struct Scale200Report: Encodable {
        var total_tabs: Int
        var cmux_pages: Int
        var web_tabs: Int
        var register_200_ms: Double
        var switch_50_ms: Double
        var close_200_ms: Double
        var total_ms: Double
        var shim_bg_color: Int
        var shim_transparent_bg: Int
        var shim_total_calls: Int
        var spare_released_after_virtual_60s: Bool
    }

    struct PumpTimelineReport: Encodable {
        var virtual_seconds: Double
        var real_ms: Double
        var speedup_x: Double
        var work_passes: Int
        var idle_wakes_per_min: Double
    }

    struct SuiteReport: Encodable {
        var geometry_motion_120hz: GeometryMotionReport
        var tab_switch_storm: TabSwitchReport
        var spare_window_and_new_tab_burst: SpareBurstReport
        var scale_200_tabs_churn: Scale200Report
        var pump_virtual_timeline: PumpTimelineReport
        var suite_wall_ms: Double
    }

    @MainActor
    static func makeRuntime(forkAPI: Int32 = 35, clock: any Clock<Duration> = ContinuousClock()) throws -> (CEFRuntime, URL) {
        FTRTBenchSpy.reset(forkAPI: forkAPI)
        let root = FileManager.default.temporaryDirectory.appending(path: "cef-ftrt-\(UUID().uuidString)", directoryHint: .isDirectory)
        let runtime = CEFRuntime(shim: try FTRTBenchSpy.library(), storage: CEFProfileStorage(root: root), clock: clock)
        _ = Unmanaged.passRetained(runtime)
        FTRTBenchSpy.runtime = runtime
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register([CEFSpareWindow.pageSetting.descriptor])
        TunableStore.shared.set(CEFSpareWindow.pageSetting.key, .bool(true))
        return (runtime, root)
    }

    @MainActor
    static func tearDown(_ runtime: CEFRuntime, _ root: URL) {
        for _ in 0..<6 { RunLoop.main.run(mode: .default, before: .distantPast) }
        runtime.spareWindow.drop(runtime: runtime)
        runtime.pageSpareWindow?.drop(runtime: runtime)
        runtime.spareWindow.onNeeded = nil
        TunableStore.shared.set(CEFSpareWindow.pageSetting.key, nil)
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor
    static func buildNestedContainer(frame: CGRect, depth: Int) -> (root: NSView, leaf: NSView) {
        let root = NSView(frame: frame)
        root.wantsLayer = true
        root.layer?.masksToBounds = true
        root.layer?.cornerRadius = 10
        var current = root
        for level in 1..<depth {
            let child = NSView(frame: current.bounds)
            child.wantsLayer = true
            if level == depth - 1 {
                child.layer?.masksToBounds = true
                child.layer?.cornerRadius = 8
            }
            current.addSubview(child)
            current = child
        }
        return (root, current)
    }
}

/// Instrumented stand-in shim for `CEFFasterThanRealTimeBench`.
nonisolated enum FTRTBenchSpy {
    nonisolated(unsafe) static var forkAPI: Int32 = 35
    nonisolated(unsafe) static var nextBrowser: Int32 = 2000
    nonisolated(unsafe) static var windows: [Int32: Int32] = [:]
    nonisolated(unsafe) static weak var runtime: CEFRuntime?

    nonisolated(unsafe) static var createWindowCalls = 0
    nonisolated(unsafe) static var tabAddCalls = 0
    nonisolated(unsafe) static var tabMoveCalls = 0
    nonisolated(unsafe) static var activateCalls = 0
    nonisolated(unsafe) static var closeCalls = 0
    nonisolated(unsafe) static var loadCalls = 0
    nonisolated(unsafe) static var bgColorCalls = 0
    nonisolated(unsafe) static var transparentCalls = 0
    nonisolated(unsafe) static var colorSchemeCalls = 0
    nonisolated(unsafe) static var frozenCalls = 0
    nonisolated(unsafe) static var devToolsCalls = 0
    nonisolated(unsafe) static var nextDevToolsMessage: Int32 = 1

    static var totalCalls: Int {
        createWindowCalls + tabAddCalls + tabMoveCalls + activateCalls + closeCalls + loadCalls
            + bgColorCalls + transparentCalls + colorSchemeCalls + frozenCalls + devToolsCalls
    }

    static func reset(forkAPI: Int32 = 35) {
        self.forkAPI = forkAPI
        nextBrowser = 2000
        windows = [:]
        runtime = nil
        clearCounts()
    }

    static func clearCounts() {
        createWindowCalls = 0; tabAddCalls = 0; tabMoveCalls = 0; activateCalls = 0
        closeCalls = 0; loadCalls = 0; bgColorCalls = 0; transparentCalls = 0
        colorSchemeCalls = 0; frozenCalls = 0; devToolsCalls = 0; nextDevToolsMessage = 1
    }

    static func library() throws -> CEFShimLibrary {
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in
            FTRTBenchSpy.createWindowCalls += 1; return 1
        }
        let tabAdd: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32 = { anchor, _, _, _ in
            FTRTBenchSpy.tabAddCalls += 1
            let browser = FTRTBenchSpy.nextBrowser; FTRTBenchSpy.nextBrowser += 1
            let win = FTRTBenchSpy.windows[anchor] ?? 0
            FTRTBenchSpy.windows[browser] = win
            MainActor.assumeIsolated { FTRTBenchSpy.runtime?.handle(.afterCreated(browser: browser, request: 0, window: win)) }
            return browser
        }
        let tabMove: @convention(c) (Int32, Int32, Int32) -> Int32 = { browser, anchor, _ in
            FTRTBenchSpy.tabMoveCalls += 1; FTRTBenchSpy.windows[browser] = FTRTBenchSpy.windows[anchor] ?? 0; return 1
        }
        let tabWindowID: @convention(c) (Int32) -> Int32 = { browser in FTRTBenchSpy.windows[browser] ?? 0 }
        let tabActivate: @convention(c) (Int32) -> Int32 = { _ in FTRTBenchSpy.activateCalls += 1; return 1 }
        let close: @convention(c) (Int32) -> Void = { _ in FTRTBenchSpy.closeCalls += 1 }
        let loadURL: @convention(c) (Int32, UnsafePointer<CChar>?) -> Void = { _, _ in FTRTBenchSpy.loadCalls += 1 }
        let bgColor: @convention(c) (Int32, UInt32) -> Int32 = { _, _ in FTRTBenchSpy.bgColorCalls += 1; return 1 }
        let transparentBg: @convention(c) (Int32, Int32) -> Int32 = { _, _ in FTRTBenchSpy.transparentCalls += 1; return 1 }
        let colorScheme: @convention(c) (Int32, Int32) -> Int32 = { _, _ in FTRTBenchSpy.colorSchemeCalls += 1; return 1 }
        let setFrozen: @convention(c) (Int32, Int32) -> Int32 = { _, _ in FTRTBenchSpy.frozenCalls += 1; return 1 }
        let devToolsCall: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _ in
            FTRTBenchSpy.devToolsCalls += 1
            let id = FTRTBenchSpy.nextDevToolsMessage; FTRTBenchSpy.nextDevToolsMessage += 1
            return id
        }
        let forkAPIVersion: @convention(c) () -> Int32 = { FTRTBenchSpy.forkAPI }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_add": unsafeBitCast(tabAdd, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_move_to_window": unsafeBitCast(tabMove, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_window_id": unsafeBitCast(tabWindowID, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_activate": unsafeBitCast(tabActivate, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_close": unsafeBitCast(close, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_load_url": unsafeBitCast(loadURL, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_browser_set_background_color": unsafeBitCast(bgColor, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_set_transparent_background": unsafeBitCast(transparentBg, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_set_color_scheme": unsafeBitCast(colorScheme, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_tab_set_frozen": unsafeBitCast(setFrozen, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_devtools_call": unsafeBitCast(devToolsCall, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_fork_api_version": unsafeBitCast(forkAPIVersion, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
