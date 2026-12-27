import AppKit
import CmuxNextDesign
import CmuxNextIcons
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Regression, memory-bound, and 120 Hz scroll-draw benchmarks for ``VerticalTabListView``
/// and the struct-keyed tab icon caches (``TabPackIconCache``, ``TabSymbolCache``, ``TabAgentMarkCache``).
@MainActor @Suite(.serialized, .closesItsWindows) struct VerticalTabListDrawingBenchTests {
    private static func makeBenchHarness() -> (list: VerticalTabListView, window: NSWindow) {
        let colors: [GroupColor?] = [.blue, .green, .purple, .orange, .pink, nil, .yellow, .cyan, .red, nil]
        var groups: [TabGroupItem] = []
        var tabs: [TabItem] = []
        for p in 0..<4 {
            var item = TabItem(id: TabID("pin-\(p)"), title: "Pinned Tab \(p)")
            item.isPinned = true
            tabs.append(item)
        }
        for g in 0..<10 {
            let gid = TabGroupID("g-\(g)")
            if let c = colors[g] {
                groups.append(TabGroupItem(id: gid, name: "Workspace Group \(g)", colorToken: c))
            } else {
                groups.append(TabGroupItem(id: gid, name: "Workspace Group \(g)", tint: .none))
            }
            for i in 0..<15 {
                let idx = g * 15 + i
                var item = TabItem(id: TabID("t-\(idx)"),
                                   title: "Long realistic browser tab title #\(idx) — github.com/manaflow-ai/cmux",
                                   groupID: gid)
                if idx % 7 == 0 { item.audio = idx % 14 == 0 ? .playing : .muted }
                if idx % 5 == 0 { item.isUnread = true }
                if idx % 9 == 0 { item.isDormant = true }
                if idx % 3 == 0, let c = colors[g] { item.tint = c }
                tabs.append(item)
            }
        }
        let model = TabStripModel(tabs: tabs, groups: groups, selectedID: TabID("t-2"))
        let list = VerticalTabListView(model: model)
        let size = NSSize(width: VerticalTabListView.expandedWidth, height: 720)
        list.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = list
        window.orderFrontRegardless()
        list.layoutSubtreeIfNeeded()
        list.relayout()
        return (list, window)
    }

    @Test func measure120HzScrollDrawFrameTime() throws {
        let (list, window) = Self.makeBenchHarness()
        defer { window.orderOut(nil) }
        let width = Int(list.bounds.width * 2)
        let height = Int(list.bounds.height * 2)
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = list.bounds.size
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))

        for i in 0..<10 {
            list.scrollOffset = CGFloat(i * 6)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            list.draw(list.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }

        let frames = 120
        var frameTimesMs: [Double] = []
        frameTimesMs.reserveCapacity(frames)
        let clock = ContinuousClock()
        let totalStart = clock.now
        for i in 0..<frames {
            list.scrollOffset = CGFloat((i * 8) % max(1, Int(list.maxScrollOffset)))
            let t0 = clock.now
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            list.draw(list.bounds)
            NSGraphicsContext.restoreGraphicsState()
            let dt = t0.duration(to: clock.now)
            frameTimesMs.append(Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15)
        }
        let total = totalStart.duration(to: clock.now)
        let totalMs = Double(total.components.seconds) * 1000.0 + Double(total.components.attoseconds) / 1e15
        let sorted = frameTimesMs.sorted()
        let p50 = sorted[frames / 2]
        let p95 = sorted[Int(Double(frames) * 0.95)]
        let avg = totalMs / Double(frames)
        print("BENCH_VERTICAL_TAB_DRAW frames=\(frames) totalMs=\(String(format: "%.2f", totalMs)) avgMs=\(String(format: "%.3f", avg)) p50Ms=\(String(format: "%.3f", p50)) p95Ms=\(String(format: "%.3f", p95))")
        let cachedCount = list.drawCache.lines.count + list.drawCache.previousLines.count
        #expect(cachedCount > 0)
        #expect(cachedCount <= VerticalTabDrawCache.maxLines * 2)
        #expect(avg < 50.0)
    }

    @Test func drawCacheBoundsLineEntriesPreservesLinesAcrossAppearanceAndSeparatesFontFamilies() {
        var cache = VerticalTabDrawCache()
        let font = Typography.body
        for i in 0..<1_000 {
            _ = cache.truncatedLine(for: "Distinct tab title #\(i) with long suffix", font: font, maxWidth: 140)
        }
        let countAfterBurst = cache.lines.count + cache.previousLines.count
        #expect(countAfterBurst <= VerticalTabDrawCache.maxLines * 2)

        let lineBefore = cache.truncatedLine(for: "Pinned Tab", font: font, maxWidth: 120)
        cache.clearColors()
        let lineAfter = cache.truncatedLine(for: "Pinned Tab", font: font, maxWidth: 120)
        #expect(lineBefore === lineAfter)

        // Changing font family at the same point size (e.g. appearance.appFont) must not reuse lines or widths.
        let systemFont = NSFont.systemFont(ofSize: 13)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let sysLine = cache.truncatedLine(for: "Same Size Different Font Family Title", font: systemFont, maxWidth: 120)
        let monoLine = cache.truncatedLine(for: "Same Size Different Font Family Title", font: monoFont, maxWidth: 120)
        #expect(sysLine !== monoLine)
        let sysWidth = cache.untruncatedWidth(for: "iiiiii", font: systemFont)
        let monoWidth = cache.untruncatedWidth(for: "iiiiii", font: monoFont)
        #expect(sysWidth != monoWidth)
    }

    @Test func iconCachesHitOnStructKeysIncludingDynamicCatalogColors() throws {
        let pack1 = try #require(TabPackIconCache.shared.image(name: .actionClose, tint: .labelColor, size: 12, scale: 2))
        let pack2 = try #require(TabPackIconCache.shared.image(name: .actionClose, tint: .labelColor, size: 12, scale: 2))
        #expect(pack1 === pack2)

        let sym1 = try #require(TabSymbolCache.shared.image(named: "chevron.down", tint: .secondaryLabelColor, pointSize: 10, size: 12, scale: 2))
        let sym2 = try #require(TabSymbolCache.shared.image(named: "chevron.down", tint: .secondaryLabelColor, pointSize: 10, size: 12, scale: 2))
        #expect(sym1 === sym2)

        let srgb = NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 1)
        let packSrgb1 = try #require(TabPackIconCache.shared.image(name: .browserTabAudio, tint: srgb, size: 12, scale: 2))
        let packSrgb2 = try #require(TabPackIconCache.shared.image(name: .browserTabAudio, tint: srgb, size: 12, scale: 2))
        #expect(packSrgb1 === packSrgb2)
    }
}
