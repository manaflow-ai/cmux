import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The native-drawn chat rows built their VoiceOver labels and titles as English Strings: a German
/// phone heard "transport-report.html, 29 additions, 0 deletions", "Copy code", "More", "1 of 2" and
/// read "Reply to …" in the composer. They come from the AgentChat catalog now.
@Suite struct NativeChatLabelsLocalizedTests {
    @Test func englishIsUnchanged() {
        #expect(ChatSpokenCounts.counts(additions: 29, deletions: 0) == "29 additions, 0 deletions")
        #expect(ChatSpokenCounts.fileOpenDiff(created: false, name: "dial.rs", additions: 3, deletions: 2)
            == "Edited dial.rs, 3 additions, 2 deletions. Open diff")
        #expect(ChatSpokenCounts.fileOpenDiff(created: true, name: "new.rs", additions: 10, deletions: 0)
            == "Created new.rs, 10 additions, 0 deletions. Open diff")
        #expect(ChatSpokenCounts.review("3 files changed", additions: 40, deletions: 2)
            == "3 files changed, 40 additions, 2 deletions. Review")
        #expect(AgentChatStore.replyPlaceholder(sessionTitle: "Refactor") == "Reply to Refactor")
        #expect(AgentChatStore.replyPlaceholder(sessionTitle: nil) == "Reply…")
    }

    /// One added line reads "1 addition", not "1 additions".
    @Test func oneLineIsSingular() {
        #expect(ChatSpokenCounts.counts(additions: 1, deletions: 1) == "1 addition, 1 deletion")
    }

    @Test func germanComesFromTheCatalog() throws {
        let path = try #require(ChatSpokenCounts.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(de("Copy code") == "Code kopieren")
        #expect(de("Reply to %@") == "Auf %@ antworten")
        #expect(de("mobile.agentChat.ax.editedFile") == "%1$@ bearbeitet, %2$@. Diff öffnen")
    }
}
