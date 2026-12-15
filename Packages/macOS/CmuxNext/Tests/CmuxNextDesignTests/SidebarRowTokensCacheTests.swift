@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CoreGraphics
import Foundation
import Testing

/// Layout passes (`SidebarUpdatedCardHost.layout`, `WebTheme`, hover cards, Sign In buttons) read
/// `SidebarRowTokens.current.card`, `.hoverCard`, `SidebarCardMetrics.cssVariables(pageZoom:cache:)`
/// and `SignInButtonMetrics` repeatedly with the same density/scale inputs. Routing these pure
/// `DesignCore` ops through `Metrics.memo.core` (`DesignCore.Cache`) avoids repeated JSON encode +
/// FFI + JSON decode work on the main thread during launch and live layout.
@Suite struct SidebarRowTokensCacheTests {
    static let compactBase = SidebarRowTokens.Base(
        rowHeight: 24, space1: 2, space2: 4, space3: 6, space4: 8,
        cornerRadius: 6, body: 12, caption: 10.5
    )
    static let codexBase = SidebarRowTokens.Base(
        rowHeight: 28, space1: 2, space2: 4, space3: 6, space4: 8,
        cornerRadius: 6, body: 13, caption: 11, isCodexDensity: true
    )

    @Test func cachedRepliesMatchUncachedAcrossDensitiesAndZooms() {
        let cache = DesignCore.Cache(limit: 256)
        let compactUncached = SidebarRowTokens(density: .compact, textSize: .standard, base: Self.compactBase)
        let compactCached = SidebarRowTokens(density: .compact, textSize: .standard, base: Self.compactBase, cache: cache)
        let comfortableCached = SidebarRowTokens(density: .comfortable, textSize: .large, base: Self.compactBase, cache: cache)
        let codexCached = SidebarRowTokens(density: .compact, textSize: .standard, base: Self.codexBase, cache: cache)

        #expect(compactCached == compactUncached, "cache is not part of value equality")
        #expect(compactCached.card == compactUncached.card)
        #expect(compactCached.card == compactCached.card)
        #expect(compactCached.card != comfortableCached.card)
        #expect(compactCached.hoverCard == compactUncached.hoverCard)
        #expect(compactCached.hoverCard != comfortableCached.hoverCard)
        #expect(compactCached.band.cache === cache)

        let css1 = compactCached.card.cssVariables(pageZoom: 1, cache: cache)
        let css2 = compactCached.card.cssVariables(pageZoom: 2, cache: cache)
        #expect(css1 == compactUncached.card.cssVariables(pageZoom: 1))
        #expect(css1 != css2)
        #expect(codexCached.rowCSSVariables(pageZoom: 1) == codexCached.rowCSSVariables(pageZoom: 1))
        #expect(codexCached.rowCSSVariables(pageZoom: 1) != codexCached.rowCSSVariables(pageZoom: 2))

        let sUncached = SignInButtonMetrics(density: DensityPreset.compact.tokens, cornerRadius: 6, scale: 1)
        let sCached = SignInButtonMetrics(density: DensityPreset.compact.tokens, cornerRadius: 6, scale: 1, cache: cache)
        let sScaled = SignInButtonMetrics(density: DensityPreset.compact.tokens, cornerRadius: 6, scale: 1.25, cache: cache)
        #expect(sCached == sUncached)
        #expect(sCached != sScaled)
    }

    @Test @MainActor func currentTokensUseSharedMemoCacheAndSpeedUpLayoutReads() {
        let live = SidebarRowTokens.current
        #expect(live.cache === Metrics.memo.core)
        let uncached = SidebarRowTokens(density: live.density, textSize: live.textSize, base: live.base)
        let density = DensityPreset.compact.tokens
        let iterations = 2_000

        // Warm cached path once.
        _ = live.card
        _ = live.hoverCard
        _ = live.card.cssVariables(pageZoom: 1, cache: Metrics.memo.core)
        _ = SignInButtonMetrics(density: density, cornerRadius: 6, scale: 1, cache: Metrics.memo.core)

        let t0 = CFAbsoluteTimeGetCurrent()
        var accUncached: CGFloat = 0
        for _ in 0..<iterations {
            let c = uncached.card
            let h = uncached.hoverCard
            let css = c.cssVariables(pageZoom: 1)
            let s = SignInButtonMetrics(density: density, cornerRadius: 6, scale: 1)
            accUncached += c.cornerRadius + h.width + s.height + CGFloat(css.count)
        }
        let uncachedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        let t1 = CFAbsoluteTimeGetCurrent()
        var accCached: CGFloat = 0
        for _ in 0..<iterations {
            let c = live.card
            let h = live.hoverCard
            let css = c.cssVariables(pageZoom: 1, cache: Metrics.memo.core)
            let s = SignInButtonMetrics(density: density, cornerRadius: 6, scale: 1, cache: Metrics.memo.core)
            accCached += c.cornerRadius + h.width + s.height + CGFloat(css.count)
        }
        let cachedMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000

        print(String(format: "BENCH SidebarRowTokensCache (%d iters): uncached=%.2f ms, cached=%.2f ms (%.2fx faster)", iterations, uncachedMs, cachedMs, uncachedMs / max(cachedMs, 0.001)))
        #expect(accCached == accUncached)
        #expect(cachedMs < uncachedMs)
    }
}
