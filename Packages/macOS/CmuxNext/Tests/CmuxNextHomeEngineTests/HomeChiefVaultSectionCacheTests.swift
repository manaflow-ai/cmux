import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor
@Suite(.serialized)
struct HomeChiefVaultSectionCacheTests {
    @Test func showCachesFormattedNamesAndRecoversFromExternalDrift() {
        let section = HomeChiefVaultSection()
        var resizes = 0
        section.onResize = { resizes += 1 }

        section.show(["OPENAI_API_KEY", "GITHUB_TOKEN"])
        #expect(section.formatCount == 1)
        #expect(!section.isHidden)
        #expect(resizes == 1)
        let formatted = section.summary.stringValue

        // Repeat show with identical names skips Set/sort/join formatting and resize callback.
        section.show(["OPENAI_API_KEY", "GITHUB_TOKEN"])
        #expect(section.formatCount == 1)
        #expect(resizes == 1)

        // External label drift invalidates the cache and restores exact text.
        section.summary.stringValue = ""
        section.show(["OPENAI_API_KEY", "GITHUB_TOKEN"])
        #expect(section.formatCount == 2)
        #expect(section.summary.stringValue == formatted)

        // Transitioning to empty hides the section once; repeat empty is a cache hit.
        section.show([])
        #expect(section.formatCount == 3)
        #expect(section.isHidden)
        section.show([])
        #expect(section.formatCount == 3)
    }
}
