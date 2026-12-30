import AppKit
@testable import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

@MainActor @Suite struct HarnessIconArtworkCacheTests {
    @Test func reusesRenderedArtForUnchangedHarnessesAndUsesBoundedFIFOEviction() {
        _ = NSApplication.shared
        let artwork = HarnessIconArtwork(maxCachedSpecs: 2)

        let alpha = HarnessIconSpec.monogram("AL", hue: 120, isOwn: true)
        let beta = HarnessIconSpec.monogram("BE", hue: 240, isOwn: false)
        let gamma = HarnessIconSpec.monogram("GA", hue: 30, isOwn: true)

        _ = artwork.lookup(for: HarnessIcons(specs: ["alpha": alpha, "beta": beta]))
        #expect(artwork.artRenderCount == 2)
        #expect(artwork.cachedSpecCount == 2)

        // Identical list hits top-level cache with zero re-renders.
        _ = artwork.lookup(for: HarnessIcons(specs: ["alpha": alpha, "beta": beta]))
        #expect(artwork.artRenderCount == 2)

        // Changing one harness reuses cached art for the unchanged harness and only renders the new spec.
        _ = artwork.lookup(for: HarnessIcons(specs: ["beta": beta, "gamma": gamma]))
        #expect(artwork.artRenderCount == 3)
        #expect(artwork.cachedSpecCount == 2)

        // Toggling isOwn on an unchanged visual spec reuses cached art.
        let betaOwned = HarnessIconSpec.monogram("BE", hue: 240, isOwn: true)
        let lookup = artwork.lookup(for: HarnessIcons(specs: ["beta": betaOwned, "gamma": gamma]))
        #expect(artwork.artRenderCount == 3)
        #expect(lookup.art["beta"]?.isOwn == true)
    }
}
