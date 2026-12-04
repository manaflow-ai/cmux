#if os(iOS)
import CmuxConversationUI
import Testing
@testable import CmuxMobileChief

/// The Chief transcript starts with no service line ("Chief" / "Runs your
/// agents"): the header above it already says Chief, and the Mac's Chief
/// transcript has none. A conversation with people has none either.
@MainActor
@Suite struct ChiefStartHeaderTests {
    @Test func chiefHasNoServiceLine() {
        let chief = ConversationPresentationOptions.chief
        #expect(chief.serviceTitle.isEmpty)
        #expect(chief.serviceSubtitle.isEmpty)
        let people = ConversationPresentationOptions.people("Ada")
        #expect(chief.serviceTitle == people.serviceTitle)
        #expect(chief.serviceSubtitle == people.serviceSubtitle)
    }

    /// Only the start line went: the composer and the header menu are Chief's still.
    @Test func chiefKeepsItsPlaceholderAndMenu() {
        let chief = ConversationPresentationOptions.chief
        #expect(chief.placeholder == String(localized: "Message Chief"))
        #expect(chief.trailingSymbol == ChiefPageMenu.symbol)
    }
}
#endif
