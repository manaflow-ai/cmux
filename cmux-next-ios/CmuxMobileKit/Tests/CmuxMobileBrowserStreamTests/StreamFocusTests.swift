#if os(iOS)
import Testing
@testable import CmuxMobileBrowserStream

/// Aziz, 2026-12-04: "when I'm focused in the browser keyboard with the shortcuts bar up, and
/// switch to terminal after that, it stays." The streamed page beside the tab on screen stays
/// mounted (the paged strip's live neighbours), so it held the keyboard and its key bar over the
/// terminal. Only the active tab's page holds the keyboard.
@Suite struct StreamFocusTests {
    @Test func theActivePageTakesAndGivesTheKeyboard() {
        #expect(StreamSurface.focus(isActive: true, keyboard: true, holdsKeyboard: false) == .take)
        #expect(StreamSurface.focus(isActive: true, keyboard: false, holdsKeyboard: true) == .resign)
        #expect(StreamSurface.focus(isActive: true, keyboard: true, holdsKeyboard: true) == .keep)
        #expect(StreamSurface.focus(isActive: true, keyboard: false, holdsKeyboard: false) == .keep)
    }

    /// Another tab became the page while this one held the keyboard: it lets it go.
    @Test func aPageThatLeftLetsTheKeyboardGo() {
        #expect(StreamSurface.focus(isActive: false, keyboard: true, holdsKeyboard: true) == .resign)
    }

    /// A page beside the active one never takes the keyboard, even when its page focuses a field
    /// (an autofocus on load): its keyboard state goes down instead.
    @Test func aPageBesideTheActiveOneNeverTakesIt() {
        #expect(StreamSurface.focus(isActive: false, keyboard: true, holdsKeyboard: false) == .lower)
        #expect(StreamSurface.focus(isActive: false, keyboard: false, holdsKeyboard: false) == .keep)
    }
}
#endif
