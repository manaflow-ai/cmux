import AppKit
@testable import CmuxNextApps
import Testing

@MainActor
@Suite struct AppStoreMarkdownViewCacheTests {
    @Test func skipsRedundantRerendersCachesIntrinsicHeightAndUsesImmutableParagraphStyles() {
        _ = NSApplication.shared
        let blocks = AppStoreMarkdownBlock.parse("""
        # Heading
        A paragraph with **bold** and `code`.

        - First bullet
        - Second bullet

        ```
        let x = 1
        ```
        """)
        let view = AppStoreMarkdownView(blocks: blocks, width: 320, openLink: { _ in })
        var renderCalls = 0
        view.renderBlocks = { input in
            renderCalls += 1
            return AppStoreMarkdownView.render(input)
        }

        // Repeat effective appearance notification with unchanged theme/scale skips re-rendering.
        view.viewDidChangeEffectiveAppearance()
        view.applyText()
        #expect(renderCalls == 0)

        // Repeated intrinsicContentSize queries return the same non-zero height cleanly.
        let size1 = view.intrinsicContentSize
        let size2 = view.intrinsicContentSize
        #expect(size1 == size2)
        #expect(size1.width == 320)
        #expect(size1.height > 0)

        // Rendered attributed string uses immutable copied NSParagraphStyle instances.
        let rendered = AppStoreMarkdownView.render(blocks)
        var styleCount = 0
        rendered.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let style = value as? NSParagraphStyle {
                styleCount += 1
                #expect(!(style is NSMutableParagraphStyle))
            }
        }
        #expect(styleCount > 0)
    }
}
