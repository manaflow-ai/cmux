import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import Testing

/// Realistic 120Hz workspaces sidebar scroll benchmark and regression suite.
/// Measures per-frame wall-clock and phase timing (scroll/realize, layout, display, commit,
/// and trackpad scrollWheel routing) across 240 workspaces in multiple groups with rich row
/// content (long titles, status subtitles, unread badges, working/waiting states, presence,
/// group headers, and pointer hovering over the scrolling list).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarScroll120HzBenchmarkTests {
    struct FrameMetrics {
        var totalMs: Double
        var cpuMs: Double
        var scrollMs: Double
        var layoutMs: Double
        var displayMs: Double
        var commitMs: Double
        var wheelMs: Double
        var realizes: Int
        var configures: Int
        var viewsMade: Int
        var reloads: Int
        var stuckUpdates: Int
    }

    private static func makeHarness(
        workspaceCount: Int = 240,
        perGroup: Int = 8,
        height: CGFloat = 900,
        pointerOverList: Bool = true,
        sticksHeaders: Bool = false
    ) -> (sidebar: SidebarView, model: SidebarModel, window: NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let now = Date()
        func makeWorkspace(_ index: Int) -> SidebarWorkspace {
            var ws = SidebarWorkspace(
                id: WorkspaceID("scroll-ws-\(index)"),
                title: "w\(index) · Feature workspace \(index) with a realistic title",
                directory: "~/Projects/cmux/worktree-\(index)",
                branch: "lane/feat-\(index)",
                status: index % 2 == 0 ? "Running tests on worker \(index % 8), step \(index)" : nil,
                lastActivity: now.addingTimeInterval(-Double(index * 45)),
                kind: index % 3 == 0 ? .terminal : .harness,
                unread: index % 5 == 0 ? .count((index % 9) + 1) : (index % 7 == 0 ? .dot : .none),
                activity: index % 6 == 0 ? .working(progress: nil) : (index % 11 == 0 ? .waiting(kind: nil) : .idle),
                agentBrand: index % 3 == 0 ? nil : "claude",
                agentName: "Claude Code"
            )
            if index % 4 == 0 {
                ws.presence = [SidebarPresence(id: "p-\(index)", name: "Claude Code", activity: .editing)]
            }
            if index % 13 == 0 { ws.muted = true }
            return ws
        }
        let colors = Array(GroupColor.allCases)
        var nodes: [SidebarNode] = []
        let groupedCount = (workspaceCount * 2) / 3
        var index = 0
        var groupIndex = 0
        while index < groupedCount {
            let end = min(groupedCount, index + perGroup)
            let members = (index..<end).map(makeWorkspace)
            nodes.append(.group(SidebarGroup(
                id: GroupID("scroll-g-\(groupIndex)"),
                name: "Project Group \(groupIndex)",
                color: colors[groupIndex % colors.count],
                workspaces: members
            )))
            index = end
            groupIndex += 1
        }
        while index < workspaceCount {
            nodes.append(.workspace(makeWorkspace(index)))
            index += 1
        }
        let model = SidebarModel(
            sections: [SidebarSection(kind: .machine(machine), nodes: nodes)],
            activeWorkspaceID: WorkspaceID("scroll-ws-0")
        )
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.list.sticksHeaders = sticksHeaders
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 260, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: height)
        window.orderFrontRegardless()
        if pointerOverList {
            let point = NSPoint(x: window.frame.minX + 130, y: window.frame.midY)
            sidebar.list.hoverCards.pointerLocation = { point }
        }
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        return (sidebar, model, window)
    }

    private static func nowMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
    }

    private static func threadCpuMs() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000.0
    }

    private static func scrollStep(
        sidebar: SidebarView,
        window: NSWindow,
        to y: CGFloat,
        wheelEvent: NSEvent? = nil
    ) -> FrameMetrics {
        _ = SidebarPerfCounters.report(reset: true)
        let clip = sidebar.scrollView.contentView
        let t0 = nowMs()
        let cpu0 = threadCpuMs()
        if let wheelEvent {
            sidebar.scrollView.scrollWheel(with: wheelEvent)
        }
        let tWheel = nowMs()
        clip.scroll(to: NSPoint(x: 0, y: y))
        sidebar.scrollView.reflectScrolledClipView(clip)
        let tScroll = nowMs()
        window.contentView?.layoutSubtreeIfNeeded()
        let tLayout = nowMs()
        window.displayIfNeeded()
        let tDisplay = nowMs()
        CATransaction.flush()
        let tCommit = nowMs()
        let counts = SidebarPerfCounters.report(reset: true)
        return FrameMetrics(
            totalMs: tCommit - t0,
            cpuMs: threadCpuMs() - cpu0,
            scrollMs: tScroll - tWheel,
            layoutMs: tLayout - tScroll,
            displayMs: tDisplay - tLayout,
            commitMs: tCommit - tDisplay,
            wheelMs: tWheel - t0,
            realizes: counts["scroll_realizes"] ?? 0,
            configures: counts["row_configures"] ?? 0,
            viewsMade: counts["row_views_made"] ?? 0,
            reloads: counts["list_reloads"] ?? 0,
            stuckUpdates: counts["stuck_header_updates"] ?? 0
        )
    }

    private static func makeTrackpadEvent(dy: Int32, phase: CGScrollPhase) -> NSEvent {
        let cg = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: 0,
            wheel3: 0
        )!.withoutHeldKeys()
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        return NSEvent(cgEvent: cg)!
    }

    private static func summarize(_ label: String, _ frames: [FrameMetrics]) -> String {
        let totals = frames.map(\.totalMs).sorted()
        let cpus = frames.map(\.cpuMs).sorted()
        func pct(_ xs: [Double], _ p: Double) -> Double {
            guard !xs.isEmpty else { return 0 }
            let idx = min(xs.count - 1, max(0, Int(Double(xs.count - 1) * p)))
            return xs[idx]
        }
        func mean(_ xs: [Double]) -> Double { xs.reduce(0, +) / Double(max(xs.count, 1)) }
        let realizes = frames.map(\.realizes).reduce(0, +)
        let configures = frames.map(\.configures).reduce(0, +)
        let viewsMade = frames.map(\.viewsMade).reduce(0, +)
        let reloads = frames.map(\.reloads).reduce(0, +)
        return String(
            format: "SCROLL120[%@] frames=%d | cpu_ms mean=%.2f p50=%.2f p95=%.2f | wall_ms mean=%.2f p50=%.2f p95=%.2f max=%.2f | phases mean ms: wheel=%.2f scroll=%.2f layout=%.2f display=%.2f commit=%.2f | realizes=%d configures=%d viewsMade=%d reloads=%d",
            label, frames.count, mean(cpus), pct(cpus, 0.5), pct(cpus, 0.95), mean(totals), pct(totals, 0.5), pct(totals, 0.95), totals.last ?? 0,
            mean(frames.map(\.wheelMs)), mean(frames.map(\.scrollMs)), mean(frames.map(\.layoutMs)),
            mean(frames.map(\.displayMs)), mean(frames.map(\.commitMs)),
            realizes, configures, viewsMade, reloads
        )
    }

    @Test func scroll240WorkspacesAcrossGroupsBenchmark() throws {
        for (label, pointer, sticky) in [
            ("pointer=false,sticky=false", false, false),
            ("pointer=true,sticky=false", true, false),
            ("pointer=true,sticky=true", true, true),
        ] {
            let (sidebar, _, window) = Self.makeHarness(
                workspaceCount: 240,
                pointerOverList: pointer,
                sticksHeaders: sticky
            )
            defer { window.close() }
            let maxY = max(0, sidebar.list.frame.height - sidebar.scrollView.contentView.bounds.height)
            let step: CGFloat = 40
            // Warm-up pass down and up to populate pool
            var y: CGFloat = 0
            while y < maxY {
                y = min(maxY, y + step)
                _ = Self.scrollStep(sidebar: sidebar, window: window, to: y)
            }
            while y > 0 {
                y = max(0, y - step)
                _ = Self.scrollStep(sidebar: sidebar, window: window, to: y)
            }
            // Measured pass down and back up
            var frames: [FrameMetrics] = []
            while y < maxY {
                y = min(maxY, y + step)
                frames.append(Self.scrollStep(sidebar: sidebar, window: window, to: y))
            }
            while y > 0 {
                y = max(0, y - step)
                frames.append(Self.scrollStep(sidebar: sidebar, window: window, to: y))
            }
            print(Self.summarize(label, frames))
            #expect(frames.map(\.reloads).reduce(0, +) == 0, "\(label): scroll triggered list reloads")
            #expect(frames.map(\.viewsMade).reduce(0, +) == 0, "\(label): steady scroll allocated new row views")
        }
    }

    @Test func trackpadScrollWheelEventOverheadBenchmark() throws {
        // Windowless SidebarScrollView avoids blocking in AppKit NSScrollingBehaviorConcurrentVBL modal event tracking.
        let scroll = SidebarScrollView(frame: NSRect(x: 0, y: 0, width: 260, height: 900))
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 10_000))
        scroll.documentView = doc
        scroll.scrollWheel(with: Self.makeTrackpadEvent(dy: -12, phase: .began))
        let count = 240
        let t0 = Self.nowMs()
        for _ in 0..<count {
            scroll.scrollWheel(with: Self.makeTrackpadEvent(dy: -10, phase: .changed))
        }
        scroll.scrollWheel(with: Self.makeTrackpadEvent(dy: 0, phase: .ended))
        let elapsed = Self.nowMs() - t0
        print(String(format: "SCROLL120[wheel_events] count=%d total_ms=%.2f per_event_us=%.1f",
                     count, elapsed, (elapsed * 1000.0) / Double(count)))
    }

    @Test func groupHeaderDirectHandoverFlipsNoHiddenState() throws {
        let (sidebar, _, window) = Self.makeHarness(workspaceCount: 240, perGroup: 6, pointerOverList: false, sticksHeaders: false)
        defer { window.close() }
        let maxY = max(0, sidebar.list.frame.height - sidebar.scrollView.contentView.bounds.height)
        // Warm up pool across the first few groups, then watch group header views during a steady downward scroll.
        var y: CGFloat = 0
        for _ in 0..<8 { y = min(maxY, y + 40); _ = Self.scrollStep(sidebar: sidebar, window: window, to: y) }
        nonisolated final class FlipBox: @unchecked Sendable { var count = 0 }
        let flips = FlipBox()
        var observations: [NSKeyValueObservation] = []
        for view in sidebar.list.rowViews.values {
            guard let header = view as? GroupHeaderRowView else { continue }
            observations.append(header.observe(\.isHidden, options: [.old, .new]) { _, change in
                if change.oldValue != change.newValue { flips.count += 1 }
            })
        }
        for _ in 0..<40 {
            y = min(maxY, y + 40)
            _ = Self.scrollStep(sidebar: sidebar, window: window, to: y)
        }
        observations.removeAll()
        #expect(flips.count == 0, "steady scroll across groups should hand GroupHeaderRowView directly without flipping isHidden")
    }

    @Test func scrollDeferredHoverControlsRevealOnPointerMove() throws {
        let (sidebar, _, window) = Self.makeHarness(workspaceCount: 120, perGroup: 8, pointerOverList: true, sticksHeaders: false)
        defer { window.close() }
        // Scroll so a new workspace row passes under the still pointer.
        _ = Self.scrollStep(sidebar: sidebar, window: window, to: 140)
        guard let hoveredKey = sidebar.list.hoveredKey, let row = sidebar.list.rowViews[hoveredKey] as? WorkspaceRowView else {
            Issue.record("expected a hovered workspace row after scrolling under pointer")
            return
        }
        #expect(sidebar.list.scrollTick.hoverControlsSuppressed, "hover controls stay deferred while scrolling under still pointer")
        #expect(!row.revealsHoverControls, "deferred scroll hover should not reveal close/more action controls mid-scroll")
        // Real pointer move onto the same row reveals hover controls immediately.
        let centerInList = NSPoint(x: row.frame.midX, y: row.frame.midY)
        let windowPoint = sidebar.list.convert(centerInList, to: nil)
        sidebar.list.updateHover(windowPoint)
        window.layoutIfNeeded()
        #expect(!sidebar.list.scrollTick.hoverControlsSuppressed, "real pointer move clears scroll hover suppression")
        #expect(row.revealsHoverControls, "hover controls reveal on real pointer move")
    }

    @Test func profileSwipeTrackerPureSwiftParity() {
        var tracker = ProfileSwipeTracker(threshold: 60)
        // Vertical gesture reports isVertical and never fires while vertical dominates.
        #expect(tracker.feed(deltaX: 0, deltaY: -12, phase: .began) == nil)
        #expect(tracker.isVertical && !tracker.isHorizontal)
        #expect(tracker.feed(deltaX: 10, deltaY: -40, phase: .changed) == nil)
        #expect(tracker.isVertical && !tracker.isHorizontal)
        #expect(tracker.feed(deltaX: 0, deltaY: 0, phase: .ended) == nil)
        #expect(!tracker.isVertical && !tracker.isHorizontal)
        // Horizontal gesture locks horizontal and steps once past threshold (60pt).
        #expect(tracker.feed(deltaX: -10, deltaY: -1, phase: .began) == nil)
        #expect(tracker.isHorizontal && !tracker.isVertical)
        #expect(tracker.feed(deltaX: -55, deltaY: 0, phase: .changed) == 1)
        #expect(tracker.feed(deltaX: -40, deltaY: 0, phase: .changed) == nil)
        #expect(tracker.feed(deltaX: 0, deltaY: 0, phase: .ended) == nil)
        #expect(!tracker.isHorizontal && !tracker.isVertical)
    }

    @Test func liveScrollHoldsNonUrgentModelChangesUntilScrollEnds() {
        let (sidebar, _, window) = Self.makeHarness(workspaceCount: 80, perGroup: 8, pointerOverList: false, sticksHeaders: false)
        defer { window.close() }
        #expect(!sidebar.scrollView.isLiveScrolling)
        sidebar.scrollView.isLiveScrolling = true
        #expect(sidebar.list.holdsModelChangeNow, "active live scroll must defer non-urgent model reloads")
        // Pointer exit while live scroll/momentum is active must NOT clear isLiveScrolling.
        sidebar.list.releaseHeldModelChangeIfPointerLeft()
        #expect(sidebar.scrollView.isLiveScrolling)
        #expect(sidebar.list.holdsModelChangeNow)
        // Scroll lifecycle ending clears isLiveScrolling and invokes onLiveScrollEnd.
        var endedCount = 0
        let wheelScroll = SidebarScrollView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        wheelScroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 2_000))
        wheelScroll.onLiveScrollEnd = { endedCount += 1 }
        wheelScroll.scrollWheel(with: Self.makeTrackpadEvent(dy: -10, phase: .began))
        #expect(wheelScroll.isLiveScrolling)
        wheelScroll.scrollWheel(with: Self.makeTrackpadEvent(dy: 0, phase: .ended))
        #expect(!wheelScroll.isLiveScrolling)
        #expect(endedCount == 1)
    }
}
