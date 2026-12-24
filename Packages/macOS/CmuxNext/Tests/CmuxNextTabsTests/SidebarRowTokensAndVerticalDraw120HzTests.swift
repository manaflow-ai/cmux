import AppKit
import CmuxNextDesign
import CmuxNextIcons
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor
@Suite(.closesItsWindows) struct SidebarRowTokensAndVerticalDraw120HzTests {
    private static func percentiles(_ samplesNs: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samplesNs.sorted()
        func at(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
            return sorted[idx] / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99), (sorted.last ?? 0) / 1_000_000.0)
    }

    private static func make212TabList() -> (VerticalTabListView, NSWindow) {
        var tabs: [TabItem] = []
        var groups: [TabGroupItem] = []
        for g in 0..<10 {
            let gid = TabGroupID("g\(g)")
            groups.append(TabGroupItem(id: gid, name: "Group \(g)", colorToken: .blue))
            for t in 0..<20 {
                tabs.append(TabItem(
                    id: TabID("t-\(g)-\(t)"),
                    title: "Session \(g)-\(t) streaming agent build",
                    icon: .icon(.terminal),
                    isPinned: false,
                    groupID: gid
                ))
            }
        }
        for p in 0..<12 {
            tabs.append(TabItem(id: TabID("pin-\(p)"), title: "Pinned \(p)", icon: .icon(.terminal), isPinned: true))
        }
        let model = TabStripModel(tabs: tabs, groups: groups, selectedID: tabs.first?.id)
        let view = VerticalTabListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 700)
        view.layoutSubtreeIfNeeded()
        view.relayout()
        return (view, window)
    }

    @Test func cachedSidebarRowTokensMatchUncachedExactValues() {
        let cached = SidebarRowTokens.current
        let uncached = SidebarRowTokens(density: cached.density, textSize: cached.textSize, base: cached.base)
        #expect(cached == uncached)
        #expect(cached.card == uncached.card)
        #expect(cached.hoverCard == uncached.hoverCard)
        #expect(cached.rowCSSVariables(pageZoom: 1) == uncached.rowCSSVariables(pageZoom: 1))
        #expect(cached.card.cssVariables(pageZoom: 1) == uncached.card.cssVariables(pageZoom: 1))
        #expect(cached.band.card == uncached.band.card)
        #expect(cached.band.hoverCard == uncached.band.hoverCard)
    }

    @Test func cachedDesignCoreLookupsAndVerticalDrawStayWellWithin120HzBudget() {
        let clock = ContinuousClock()
        let tokens = SidebarRowTokens.current
        // Warm cache once
        _ = tokens.card
        _ = tokens.hoverCard
        let cardMetrics = tokens.card
        _ = cardMetrics.cssVariables(pageZoom: 1)

        var cardSamples: [Double] = []
        cardSamples.reserveCapacity(120)
        for _ in 0..<120 {
            let d = clock.measure { _ = SidebarRowTokens.current.card }
            cardSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let card = Self.percentiles(cardSamples)

        var hoverSamples: [Double] = []
        hoverSamples.reserveCapacity(120)
        for _ in 0..<120 {
            let d = clock.measure { _ = SidebarRowTokens.current.hoverCard }
            hoverSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let hover = Self.percentiles(hoverSamples)

        var cssSamples: [Double] = []
        cssSamples.reserveCapacity(60)
        for _ in 0..<60 {
            let d = clock.measure { _ = cardMetrics.cssVariables(pageZoom: 1) }
            cssSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let css = Self.percentiles(cssSamples)

        let (list, window) = Self.make212TabList()
        defer { window.closeAfterTest() }
        _ = window
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 440, pixelsHigh: 1400,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        rep.size = NSSize(width: 220, height: 700)
        let baseCtx = NSGraphicsContext(bitmapImageRep: rep)!
        let flippedCtx = NSGraphicsContext(cgContext: baseCtx.cgContext, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flippedCtx
        list.draw(list.bounds)
        var drawSamples: [Double] = []
        drawSamples.reserveCapacity(60)
        for i in 0..<60 {
            list.scrollOffset = CGFloat(i * 30)
            let d = clock.measure { list.draw(list.bounds) }
            drawSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        NSGraphicsContext.restoreGraphicsState()
        let draw = Self.percentiles(drawSamples)

        print(String(format: "AFTER sidebar_row_tokens_card: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", card.p50, card.p95, card.p99, card.max))
        print(String(format: "AFTER sidebar_row_tokens_hover_card: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", hover.p50, hover.p95, hover.p99, hover.max))
        print(String(format: "AFTER sidebar_card_css_variables: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", css.p50, css.p95, css.p99, css.max))
        print(String(format: "AFTER vertical_tab_list_draw_frame (212 tabs): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", draw.p50, draw.p95, draw.p99, draw.max))

        #expect(card.p95 < 0.05, "cached SidebarRowTokens.card p95=\(card.p95) ms")
        #expect(hover.p95 < 0.05, "cached SidebarRowTokens.hoverCard p95=\(hover.p95) ms")
        #expect(css.p95 < 0.05, "cached SidebarCardMetrics.cssVariables p95=\(css.p95) ms")
        #expect(draw.p95 < 8.33, "vertical tab list draw p95=\(draw.p95) ms exceeds 120Hz frame budget")
    }
}
