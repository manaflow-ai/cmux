import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
@testable import CmuxNextMacScreen
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// Deterministic 120Hz (< 8.33 ms / frame) frame-budget benchmark & regression suite covering:
/// 1. Horizontal `TabStripView` scrolling across 200 tabs (+ 20 pinned tabs) and clamped overscroll.
/// 2. Vertical `VerticalTabListView` scrolling, binary-search hit-testing, lazy AX frame updates, and tracking-area reuse.
/// 3. Canvas `ScreenContentView` & `LayoutRootView` tracking-area stability and 120Hz `mouseMoved` budget.
/// 4. `SidebarListView` 120Hz scroll realize across 200 workspaces in 20 groups.
/// 5. `MacScreenDevicesSettings.Labels.current` cached reads.
@MainActor @Suite(.serialized, .closesItsWindows) struct Native120HzScrollSmoothnessBenchTests {
    static let frameBudgetMs = 8.33

    private static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func percentiles(_ samples: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samples.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0, 0) }
        func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q))] }
        return (at(0.50), at(0.95), at(0.99), sorted[sorted.count - 1])
    }

    private static func scrollEvent(dx: Int32 = 0, dy: Int32 = 0) throws -> NSEvent {
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)?.withoutHeldKeys())
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        return try #require(NSEvent(cgEvent: cg))
    }

    private static func mouseMovedEvent(in window: NSWindow, at point: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: point,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ))
    }

    @Test func horizontalTabStrip120HzScrollBudgetAndClampedNoOp() throws {
        _ = NSApplication.shared
        let pinned = (0..<20).map { TabItem(id: TabID("p\($0)"), title: "Pinned \($0)", isPinned: true) }
        let unpinned = (0..<200).map { TabItem(id: TabID("t\($0)"), title: "Agent Workspace Tab #\($0) — streaming output") }
        let model = TabStripModel(tabs: pinned + unpinned, selectedID: TabID("t0"))
        let strip = TabStripView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 44), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        strip.frame = NSRect(x: 0, y: 0, width: 900, height: 44)
        window.contentView = strip
        strip.layoutSubtreeIfNeeded()
        strip.sync(fromModel: true)

        #expect(strip.result.isOverflowing, "200 tabs in 900 pt strip must overflow")
        strip.scrollOffset = 0
        strip.applyFrames()

        // Clamped scroll at left edge (offset == 0, scrolling right / positive delta) must do zero frame passes.
        let clampedEvent = try Self.scrollEvent(dx: 24)
        let passesBeforeClamp = strip.rowPasses.frames
        let clock = ContinuousClock()
        var clampSamples: [Double] = []
        clampSamples.reserveCapacity(60)
        for _ in 0..<60 {
            let dt = clock.measure { strip.scrollWheel(with: clampedEvent) }
            clampSamples.append(Self.ms(dt))
        }
        let clampStats = Self.percentiles(clampSamples)
        print("BENCH-120HZ horizontal_tab_strip_clamped tabs=220 p50_ms=\(String(format: "%.4f", clampStats.p50)) p95_ms=\(String(format: "%.4f", clampStats.p95)) p99_ms=\(String(format: "%.4f", clampStats.p99)) max_ms=\(String(format: "%.4f", clampStats.max))")
        #expect(strip.rowPasses.frames == passesBeforeClamp, "clamped overscroll ticks must not rerun applyFrames")

        // Active 120Hz horizontal scroll across 200 tabs: pinned tabs must not get redundant frame writes.
        let pinnedWritesBefore = pinned.reduce(0) { $0 + (strip.cells[$1.id]?.workCounts.frames ?? 0) }
        let scrollLeft = try Self.scrollEvent(dx: -18)
        let scrollRight = try Self.scrollEvent(dx: 18)
        var samples: [Double] = []
        samples.reserveCapacity(120)
        for i in 0..<120 {
            let ev = i < 60 ? scrollLeft : scrollRight
            let dt = clock.measure { strip.scrollWheel(with: ev) }
            samples.append(Self.ms(dt))
        }
        let pinnedWritesAfter = pinned.reduce(0) { $0 + (strip.cells[$1.id]?.workCounts.frames ?? 0) }
        let stats = Self.percentiles(samples)
        print("BENCH-120HZ horizontal_tab_strip_scroll tabs=220 p50_ms=\(String(format: "%.3f", stats.p50)) p95_ms=\(String(format: "%.3f", stats.p95)) p99_ms=\(String(format: "%.3f", stats.p99)) max_ms=\(String(format: "%.3f", stats.max))")
        #expect(pinnedWritesAfter == pinnedWritesBefore, "scrolling unpinned tabs must not rewrite pinned tab cell frames")
        #expect(stats.p95 < Self.frameBudgetMs, "horizontal tab strip scroll p95 (\(stats.p95) ms) must stay under 120Hz 8.33 ms budget")
    }

    @Test func verticalTabList120HzScrollHitTestAndLazyAX() throws {
        _ = NSApplication.shared
        let groups = (0..<10).map { TabGroupItem(id: TabGroupID("g\($0)"), name: "Group \($0)", colorToken: .blue) }
        let pinned = (0..<12).map { TabItem(id: TabID("vp\($0)"), title: "Pinned \($0)", isPinned: true) }
        let tabs = (0..<200).map { TabItem(id: TabID("vt\($0)"), title: "Session \($0) — live stream", groupID: TabGroupID("g\($0 % 10)")) }
        let model = TabStripModel(tabs: pinned + tabs, groups: groups, selectedID: TabID("vt0"))
        let list = VerticalTabListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        list.frame = NSRect(x: 0, y: 0, width: VerticalTabListView.expandedWidth, height: 600)
        window.contentView = list
        list.layoutSubtreeIfNeeded()
        list.relayout()

        // Tracking area must stay identical across repeated updateTrackingAreas calls.
        list.updateTrackingAreas()
        let firstArea = try #require(list.trackingAreas.first)
        for _ in 0..<5 { list.updateTrackingAreas() }
        #expect(list.trackingAreas.count == 1 && list.trackingAreas.first === firstArea)

        // Binary-search row(at:) parity against linear scan across pinned, headers, tabs, gaps, and edges.
        let layout = list.listLayout
        func linearRow(at point: CGPoint) -> VerticalTabListLayout.Row? {
            layout.rows.first { row in
                switch row.kind {
                case .pinned: row.frame.contains(point)
                case .separator: false
                default: point.y >= row.frame.minY && point.y < row.frame.maxY && point.x >= 0 && point.x < layout.width
                }
            }
        }
        for row in layout.rows {
            let mid = CGPoint(x: row.frame.midX, y: row.frame.midY)
            #expect(layout.row(at: mid) == linearRow(at: mid))
        }
        for probe in [CGPoint(x: 20, y: -5), CGPoint(x: 20, y: layout.contentHeight + 10), CGPoint(x: -1, y: 100), CGPoint(x: layout.width + 2, y: 100)] {
            #expect(layout.row(at: probe) == linearRow(at: probe))
        }

        // Clamped scroll at top edge must not dirty needsDisplay or AX frames.
        list.displayIfNeeded()
        list.accessibilityFramesDirty = false
        let clampedUp = try Self.scrollEvent(dy: 20)
        for _ in 0..<30 { list.scrollWheel(with: clampedUp) }
        #expect(!list.needsDisplay && !list.accessibilityFramesDirty, "clamped vertical tab scroll must be a no-op")

        // Active 120Hz vertical scroll + hit testing across 212 tabs.
        let scrollDown = try Self.scrollEvent(dy: -24)
        let scrollUp = try Self.scrollEvent(dy: 24)
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(120)
        for i in 0..<120 {
            let ev = i < 60 ? scrollDown : scrollUp
            let dt = clock.measure { list.scrollWheel(with: ev) }
            samples.append(Self.ms(dt))
        }
        #expect(list.accessibilityFramesDirty, "scroll defers AX frame flush until queried")
        _ = list.accessibilityChildren()
        #expect(!list.accessibilityFramesDirty, "accessibilityChildren flushes deferred AX frames")
        if let sampleRow = layout.rows.first(where: { if case .tab = $0.kind { true } else { false } }),
           case let .tab(tabID) = sampleRow.kind,
           let ax = list.accessibilityRows[tabID] {
            let expectedRect = list.viewRect(sampleRow.frame)
            let expectedAX = CGRect(x: expectedRect.minX, y: list.bounds.height - expectedRect.maxY, width: expectedRect.width, height: expectedRect.height)
            #expect(ax.accessibilityFrameInParentSpace() == expectedAX)
        }

        let stats = Self.percentiles(samples)
        print("BENCH-120HZ vertical_tab_list_scroll tabs=212 p50_ms=\(String(format: "%.3f", stats.p50)) p95_ms=\(String(format: "%.3f", stats.p95)) p99_ms=\(String(format: "%.3f", stats.p99)) max_ms=\(String(format: "%.3f", stats.max))")
        #expect(stats.p95 < Self.frameBudgetMs, "vertical tab list scroll p95 (\(stats.p95) ms) must stay under 120Hz 8.33 ms budget")
    }

    @Test func layoutAndScreenTrackingAreasStayStableUnder120HzPointerMotion() throws {
        _ = NSApplication.shared
        final class DummyProvider: LayoutPaneContentProvider {
            func makeContentView(for pane: PaneID) -> NSView { NSView() }
        }
        let node = SplitNode.split("s", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2"))
        let model = LayoutModel(
            screens: [LayoutScreen(id: "scr", name: "scr", layout: .columns([LayoutColumn(id: "c0", width: 1, root: node)]))],
            activeScreenID: "scr",
            focusedPane: "p1"
        )
        let root = LayoutRootView(model: model, contentProvider: DummyProvider())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        root.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        window.contentView = root
        root.layoutSubtreeIfNeeded()

        root.updateTrackingAreas()
        let rootArea = try #require(root.trackingAreas.first)
        for _ in 0..<5 { root.updateTrackingAreas() }
        #expect(root.trackingAreas.count == 1 && root.trackingAreas.first === rootArea)

        let screenView = try #require(root.screenViews["scr"])
        screenView.updateTrackingAreas()
        let screenArea = try #require(screenView.trackingAreas.first)
        for _ in 0..<5 { screenView.updateTrackingAreas() }
        #expect(screenView.trackingAreas.count == 1 && screenView.trackingAreas.first === screenArea)

        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(120)
        for i in 0..<120 {
            let pt = CGPoint(x: 50 + CGFloat(i) * 8, y: 300)
            let ev = try Self.mouseMovedEvent(in: window, at: pt)
            let dt = clock.measure {
                root.mouseMoved(with: ev)
                screenView.dividerPointer.mouseMoved(with: ev)
            }
            samples.append(Self.ms(dt))
        }
        let stats = Self.percentiles(samples)
        print("BENCH-120HZ canvas_pointer_hover panes=2 p50_ms=\(String(format: "%.3f", stats.p50)) p95_ms=\(String(format: "%.3f", stats.p95)) p99_ms=\(String(format: "%.3f", stats.p99)) max_ms=\(String(format: "%.3f", stats.max))")
        #expect(stats.p95 < Self.frameBudgetMs, "canvas pointer hover p95 (\(stats.p95) ms) must stay under 120Hz 8.33 ms budget")
    }

    @Test func sidebar120HzScrollRealizeAcross200GroupedWorkspaces() throws {
        _ = NSApplication.shared
        let groups: [SidebarNode] = (0..<20).map { g in
            let workspaces = (0..<10).map { w in
                SidebarWorkspace(id: WorkspaceID("w-\(g)-\(w)"), title: "Workspace \(g)-\(w)")
            }
            return .group(SidebarGroup(id: GroupID("g-\(g)"), name: "Project \(g)", workspaces: workspaces))
        }
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: groups)])
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 700)
        window.contentView = sidebar
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.fitToClip()

        let clip = sidebar.scrollView.contentView
        let maxY = max(0, sidebar.list.frame.height - clip.bounds.height)
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(120)
        for i in 0..<120 {
            let t = i < 60 ? Double(i) / 60.0 : Double(120 - i) / 60.0
            let y = CGFloat(t) * maxY
            let dt = clock.measure {
                clip.scroll(to: NSPoint(x: 0, y: y))
                sidebar.scrollView.reflectScrolledClipView(clip)
            }
            samples.append(Self.ms(dt))
        }
        let stats = Self.percentiles(samples)
        print("BENCH-120HZ sidebar_scroll_realize workspaces=200 groups=20 p50_ms=\(String(format: "%.3f", stats.p50)) p95_ms=\(String(format: "%.3f", stats.p95)) p99_ms=\(String(format: "%.3f", stats.p99)) max_ms=\(String(format: "%.3f", stats.max))")
        #expect(stats.p95 < Self.frameBudgetMs, "sidebar scroll realize p95 (\(stats.p95) ms) must stay under 120Hz 8.33 ms budget")
    }

    @Test func macScreenDevicesSettingsLabelsCachedUnder120HzBudget() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "mac-screen-120hz-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = MacScreenDevicesSettings(pages: MacScreenPages(store: MacScreenStore(file: dir.appending(path: "mac-screen.json")), work: BackgroundWork()))
        let first = settings.currentLabels()
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(200)
        for _ in 0..<200 {
            let dt = clock.measure {
                let again = settings.currentLabels()
                #expect(again == first)
            }
            samples.append(Self.ms(dt))
        }
        let stats = Self.percentiles(samples)
        print("BENCH-120HZ devices_settings_labels_read n=200 p50_ms=\(String(format: "%.4f", stats.p50)) p95_ms=\(String(format: "%.4f", stats.p95)) p99_ms=\(String(format: "%.4f", stats.p99)) max_ms=\(String(format: "%.4f", stats.max))")
        #expect(stats.p95 < 0.5, "cached currentLabels() p95 (\(stats.p95) ms) must be sub-0.5 ms")
    }
}
