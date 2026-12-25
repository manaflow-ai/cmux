import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import QuartzCore
import Testing

/// Throwaway: what one space switch costs by click with the slide, by click at rest and by swipe, in one process.
@MainActor @Suite(.serialized)
struct SpaceRowProbeTests {
    private func settle(_ bench: SpaceSwitchBench) {
        let paging = bench.controller.sidebar.container.sidebarView.spacePaging
        paging.endSwitchSlide()
        paging.endPaging()
        bench.controller.window?.contentView?.layoutSubtreeIfNeeded()
        bench.controller.window?.displayIfNeeded()
        CATransaction.flush()
        bench.drain()
    }

    private func draw(_ bench: SpaceSwitchBench) {
        bench.controller.window?.contentView?.layoutSubtreeIfNeeded()
        bench.controller.window?.displayIfNeeded()
        CATransaction.flush()
    }

    @Test(arguments: [20, 50, 826])
    func oneSwitch(_ total: Int) async throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let bench = try await SpaceSwitchBench(total: total, panes: true, registered: true)
        defer { bench.close() }
        let paging = bench.controller.sidebar.container.sidebarView.spacePaging
        var wall: [String: [Double]] = [:], cpu: [String: [Double]] = [:], rows: [String: [Double]] = [:], slid: [String: Int] = [:]
        for room in [1, 0, 1, 0] { _ = try await bench.switchTo(bench.rooms[room]); settle(bench) }
        // Two of each mode in turn, so each mode goes both ways and both modes see the same host.
        for round in 0..<40 {
            let mode = round % 4 < 2 ? "click-slide" : "click-rest"
            paging.slidesNextSwitch = mode == "click-slide"
            let sample = try await bench.switchTo(bench.rooms[(round + 1) % 2])
            if paging.slideOut != nil { slid[mode, default: 0] += 1 }
            wall[mode, default: []].append(sample.wallMs)
            cpu[mode, default: []].append(sample.cpuMs)
            rows[mode, default: []].append(Double(sample.counters["layout_rows"] ?? 0))
            settle(bench)
        }
        print("SPACE-PROBE-SWIPES n=\(total)")
        for round in 0..<20 {
            let room = bench.rooms[(round + 1) % 2], way: CGFloat = round % 2 == 0 ? -1 : 1
            _ = SidebarView.perfCounters(reset: true)
            let began = CACurrentMediaTime()
            paging.scroll(.began, deltaX: way * 160, time: 0)
            paging.scroll(.changed, deltaX: way * 60, time: 0.05)
            draw(bench)
            let held = CACurrentMediaTime()
            paging.scroll(.ended, deltaX: 0, time: 0.06)
            var spins = 0
            while !bench.shows(room), spins < 5_000 {
                bench.drain()
                await Task.yield()
                spins += 1
            }
            draw(bench)
            let shown = CACurrentMediaTime()
            if spins == 5_000 { slid["swipe-never-shown", default: 0] += 1 }
            wall["swipe-start", default: []].append((held - began) * 1_000)
            wall["swipe-release", default: []].append((shown - held) * 1_000)
            rows["swipe", default: []].append(Double(SidebarView.perfCounters(reset: true)["layout_rows"] ?? 0))
            settle(bench)
        }
        func text(_ values: [Double]) -> String {
            let v = values.sorted()
            return String(format: "median=%.2f min=%.2f max=%.2f count=%d", v[v.count / 2], v[0], v[v.count - 1], v.count)
        }
        for (name, values) in [("wall_ms", wall), ("cpu_ms", cpu), ("layout_rows", rows)] {
            for mode in values.keys.sorted() { print("SPACE-PROBE-RESULT n=\(total) \(name) \(mode) \(text(values[mode] ?? [0]))") }
        }
        print("SPACE-PROBE-RESULT n=\(total) slid \(slid)")
        #expect(slid["click-slide"] == 20 && slid["click-rest"] == nil && slid["swipe-never-shown"] == nil)
    }
}
