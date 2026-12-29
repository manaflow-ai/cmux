import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct ThemedLabelCacheTests {
    @Test func labelAndImageViewSkipRedundantThemeWritesAndRespectDirectOverrides() {
        _ = NSApplication.shared
        let label = ThemedLabel(labelWithString: "Status")
        var labelApplies = 0
        label.onApplyTextColor = { labelApplies += 1 }

        label.viewDidMoveToWindow()
        #expect(labelApplies == 1)

        // Repeated appearance/window/unhide callbacks and identical ink assignment skip redundant writes.
        label.viewDidChangeEffectiveAppearance()
        label.viewDidUnhide()
        label.ink = .primary
        #expect(labelApplies == 1)

        // Changing ink applies once.
        label.ink = .secondary
        #expect(labelApplies == 2)

        // Direct external textColor override invalidates cache so next theme pass restores ink.
        label.textColor = .systemRed
        label.viewDidChangeEffectiveAppearance()
        #expect(labelApplies == 3)

        let imageView = ThemedImageView()
        var tintApplies = 0
        imageView.onApplyTintColor = { tintApplies += 1 }
        imageView.ink = .secondary
        #expect(tintApplies == 1)
        imageView.ink = .secondary
        imageView.viewDidChangeEffectiveAppearance()
        #expect(tintApplies == 1)
        imageView.ink = .danger
        #expect(tintApplies == 2)
    }

    @Test func freshInkAssignmentAndPostOverrideRestorationApplyThemeColors() {
        _ = NSApplication.shared
        let label = ThemedLabel()
        var labelApplies = 0
        label.onApplyTextColor = { labelApplies += 1 }

        // Setting ink = .primary on a freshly created label applies theme color once.
        label.ink = .primary
        #expect(labelApplies == 1)
        label.ink = .primary
        #expect(labelApplies == 1)

        // Direct textColor override clears appliedColorKey so setting the same ink restores theme color.
        label.textColor = .systemRed
        label.ink = .primary
        #expect(labelApplies == 2)
        #expect(label.textColor != .systemRed)

        let imageView = ThemedImageView()
        var tintApplies = 0
        imageView.onApplyTintColor = { tintApplies += 1 }

        imageView.ink = .secondary
        #expect(tintApplies == 1)

        // Direct contentTintColor override clears appliedTintKey so setting the same ink restores theme tint.
        imageView.contentTintColor = .systemRed
        imageView.ink = .secondary
        #expect(tintApplies == 2)
        #expect(imageView.contentTintColor != .systemRed)
    }
}
