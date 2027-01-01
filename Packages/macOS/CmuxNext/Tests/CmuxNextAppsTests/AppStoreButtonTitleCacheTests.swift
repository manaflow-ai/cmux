import AppKit
import os
@testable import CmuxNextApps
import Testing

/// Caches attributed title construction across hover/press and appearance no-ops on ``AppStoreButton``.
@MainActor @Suite struct AppStoreButtonTitleCacheTests {
    @Test func appStoreButtonCachesAttributedTitleAndInvalidatesOnEnableToggle() {
        let button = AppStoreButton("Install", style: .primary) {}
        var titleBuilds = 0
        button.makeAttributedTitle = { title, font, color in
            titleBuilds += 1
            return NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
        }

        // Repeat unchanged enable assignment and appearance callback skip rebuilding attributedTitle.
        button.isEnabled = true
        button.viewDidChangeEffectiveAppearance()
        #expect(titleBuilds == 0)

        // Disabling changes title alpha -> rebuilds once; repeat disable is a no-op.
        button.isEnabled = false
        button.isEnabled = false
        #expect(titleBuilds == 1)

        // Re-enabling restores full ink once.
        button.isEnabled = true
        #expect(titleBuilds == 2)
    }

    @Test func layoutGuardsCornerRadiusWritesAcrossRepeatedBounds() throws {
        let button = AppStoreButton("Install", style: .primary) {}
        let layer = try #require(button.layer)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let observation = layer.observe(\.cornerRadius, options: [.new]) { _, _ in
            writes.withLock { $0 += 1 }
        }
        defer { observation.invalidate() }

        button.frame = CGRect(x: 0, y: 0, width: 120, height: 32)
        button.layout()
        #expect(writes.withLock { $0 } == 1)

        button.layout()
        button.layout()
        #expect(writes.withLock { $0 } == 1, "unchanged bounds skip redundant CALayer.cornerRadius writes")

        button.frame = CGRect(x: 0, y: 0, width: 120, height: 18)
        button.layout()
        #expect(writes.withLock { $0 } == 2, "resized bounds update CALayer.cornerRadius")
    }
}
