import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct ThemedControlsCacheTests {
    @Test func bezelButtonSkipsRedundantTitleRebuildsAndInvalidatesOnChange() {
        _ = NSApplication.shared
        let button = ThemedBezelButton(frame: .zero)
        var builds = 0
        button.makeAttributedTitle = { title, keyHint, font, ink, hint in
            builds += 1
            return keyHint?.attributedTitle(title, font: font, color: ink, hintColor: hint)
                ?? NSAttributedString(string: title, attributes: [.foregroundColor: ink, .font: font])
        }

        button.title = "Save"
        #expect(builds == 1)

        // Setting the identical title/state/appearance skips rebuilding attributedTitle.
        button.title = "Save"
        button.isEnabled = true
        button.viewDidChangeEffectiveAppearance()
        #expect(builds == 1)

        // Disabling changes resolved inks and rebuilds once; redundant disable is a no-op.
        button.isEnabled = false
        #expect(builds == 2)
        button.isEnabled = false
        #expect(builds == 2)

        // Adding a keyHint invalidates once.
        button.keyHint = .return
        #expect(builds == 3)
        button.keyHint = .return
        #expect(builds == 3)
    }
}
