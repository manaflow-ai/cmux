import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor
@Suite struct StatusIndicatorSublayerCacheTests {
    @Test func dotsAndBarsReuseCGPathAcrossSteadyStateRebuildsAndInvalidateOnGeometryChange() throws {
        let indicator = StatusIndicatorLayer()
        indicator.contentsScale = 2
        let rect = CGRect(x: 0, y: 0, width: 12, height: 12)

        indicator.buildDots(in: rect, bars: false)
        let firstKey = try #require(indicator.dotsGeometryKey)
        let dotLayer = try #require(indicator.dotsLayer?.sublayers?.first as? CAShapeLayer)
        let firstPath = try #require(dotLayer.path)

        // Repeat steady-state build reuses the exact same CGPath without reallocating.
        indicator.buildDots(in: rect, bars: false)
        #expect(indicator.dotsGeometryKey == firstKey)
        #expect(dotLayer.path === firstPath)

        // Switching to bars invalidates and rebuilds the CGPath.
        indicator.buildDots(in: rect, bars: true)
        #expect(indicator.dotsGeometryKey != firstKey)
        #expect(dotLayer.path !== firstPath)

        // Removing clears both layer and cache key.
        indicator.removeDots()
        #expect(indicator.dotsLayer == nil)
        #expect(indicator.dotsGeometryKey == nil)
    }

    @Test func unreadCenterDotReusesCGPathAndUpdatesColorCleanly() throws {
        let indicator = StatusIndicatorLayer()
        indicator.contentsScale = 2
        indicator.frame = CGRect(x: 0, y: 0, width: 12, height: 12)
        indicator.apply(StatusIndicatorPlan(glyph: .arc, animation: .spin, tint: .spinner), config: StatusIndicatorConfig())
        let colors = StatusIndicatorLayer.Colors(
            loading: NSColor.systemGray.cgColor,
            attention: NSColor.systemYellow.cgColor,
            danger: NSColor.systemRed.cgColor,
            success: NSColor.systemGreen.cgColor
        )
        indicator.colors = colors
        indicator.unreadOverlay = .centerDot

        let dotLayer = try #require(indicator.centerDotLayer)
        let firstKey = try #require(indicator.centerDotGeometryKey)
        let firstPath = try #require(dotLayer.path)

        // Rebuilding with the same rect keeps the exact same CGPath.
        indicator.rebuildUnreadOverlay(in: CGRect(x: 0, y: 0, width: 12, height: 12))
        #expect(indicator.centerDotGeometryKey == firstKey)
        #expect(dotLayer.path === firstPath)

        // Resizing invalidates the cached CGPath.
        indicator.rebuildUnreadOverlay(in: CGRect(x: 0, y: 0, width: 16, height: 16))
        #expect(indicator.centerDotGeometryKey != firstKey)
        #expect(dotLayer.path !== firstPath)

        // Applying a new unread color updates fillColor.
        var customColors = colors
        customColors.unread = NSColor.systemPurple.cgColor
        indicator.applyUnreadOverlayColor(customColors)
        #expect(dotLayer.fillColor == customColors.unread)

        // Removing clears layer and cache key.
        indicator.removeCenterDot()
        #expect(indicator.centerDotLayer == nil)
        #expect(indicator.centerDotGeometryKey == nil)
    }

    @Test func markBuildGuardsContentsScaleAndReusesMaskContents() throws {
        let indicator = StatusIndicatorLayer()
        indicator.contentsScale = 2
        let rect = CGRect(x: 0, y: 0, width: 12, height: 12)

        indicator.buildMark(.glyph(.check), in: rect)
        let firstKey = try #require(indicator.markKey)
        let firstContents = indicator.markLayer?.mask?.contents as AnyObject?
        #expect(firstContents != nil)
        #expect(indicator.markLayer?.mask?.contentsScale == 2)

        // Steady-state rebuild keeps the exact same mask contents.
        indicator.buildMark(.glyph(.check), in: rect)
        #expect(indicator.markKey == firstKey)
        #expect((indicator.markLayer?.mask?.contents as AnyObject?) === firstContents)
    }
}
