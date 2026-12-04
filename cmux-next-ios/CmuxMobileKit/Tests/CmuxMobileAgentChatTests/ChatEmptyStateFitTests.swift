#if os(iOS)
import CoreGraphics
import Testing
@testable import CmuxMobileAgentChat

/// I17: the new-chat prompt never draws under the composer. It shows only when it fits whole
/// between the header and the composer (Aziz's screenshot: a card under the composer and its
/// Paste/AutoFill menu with the keyboard up).
struct ChatEmptyStateFitTests {
    @Test func thePromptShowsWhenItFitsWithItsMarginsAndNotOtherwise() {
        let m = ChatEmptyStateFit.margin
        #expect(ChatEmptyStateFit.fits(content: 140, open: 400))
        #expect(ChatEmptyStateFit.fits(content: 140, open: 140 + 2 * m))
        #expect(!ChatEmptyStateFit.fits(content: 140, open: 140 + 2 * m - 1))
        // Keyboard up on an iPhone 16e at the largest text size: the prompt is taller than the gap.
        #expect(!ChatEmptyStateFit.fits(content: 260, open: 180))
        // Not measured yet: nothing to show.
        #expect(!ChatEmptyStateFit.fits(content: 0, open: 400))
    }
}
#endif
