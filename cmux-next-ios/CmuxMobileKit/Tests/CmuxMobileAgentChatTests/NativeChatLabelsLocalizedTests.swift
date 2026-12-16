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

    /// A finished turn's fold read "Worked for 1m", the chat's first line "Session started 3. Dez. 2026, 9:00"
    /// and every disclosure's VoiceOver value "Collapsed" on a German phone: they were English Strings.
    @MainActor @Test func foldSessionLineAndDisclosureComeFromTheCatalog() throws {
        #expect(MacTurnFold.label(.completed, 60_000, calls: 0) == "Worked for 1m")
        #expect(MacTurnFold.label(.failed, 40_000, calls: 0) == "Failed after 40s")
        #expect(MacTurnFold.label(.cancelled, 40_000, calls: 0, cause: "person") == "You stopped after 40s")
        #expect(MacTurnFold.label(.completed, nil, calls: 1) == "1 tool call")
        #expect(MacTurnFold.label(.completed, nil, calls: 3) == "3 tool calls")
        #expect(ChatSpokenCounts.disclosure(open: true) == "Expanded")
        #expect(ChatSpokenCounts.disclosure(open: false) == "Collapsed")
        let path = try #require(ChatSpokenCounts.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(de("mobile.agentChat.fold.workedFor") == "Gearbeitet: %@")
        #expect(de("mobile.agentChat.session.started") == "Sitzung gestartet am %@")
        #expect(de("mobile.agentChat.ax.collapsed") == "Reduziert")
        #expect(String.localizedStringWithFormat(de("%lld tool calls"), 3) == "3 Toolaufrufe")
        // Labels picked by a ternary of two English literals (`bookmarkedOnly ? "…" : "Previous Turn"`).
        #expect(de("Previous Turn") == "Vorheriger Durchgang")
        #expect(de("Voice Mode") == "Sprachmodus")
        #expect(de("Show more") == "Mehr anzeigen")
        // The drawn (UIKit) rows: their disclosure hint and the answer's Copy, Share and Retry hits.
        #expect(de("mobile.agentChat.ax.showsDetails") == "Zeigt Details")
        #expect(de("mobile.agentChat.ax.viewedFile") == "%@, angesehen")
        #expect(PromptMenuText.retry == "Retry")
    }

    /// A failed turn's sentence ("Claude is rate limited…"), the retry line ("Waiting for capacity"),
    /// a returned prompt's reason and the permission card's "Claude wants to run a command" were
    /// English Strings: a German phone showed them in English under a German "Agent gestoppt".
    @MainActor @Test func failureRetryAndPermissionWordsComeFromTheCatalog() throws {
        #expect(TurnFailureCopy(message: "API Error: 429 rate_limit_error", harness: "claude", harnessName: "Claude").sentence
            == "Claude is rate limited or out of capacity. Try again in a moment, or switch model.")
        #expect(PermissionCard.heading("Claude", plan: false, kind: .execute) == "Claude wants to run a command")
        #expect(PermissionCard.heading("Codex", plan: true, kind: nil) == "Codex wants to start on this plan")
        #expect(AgentChatStore.unreachableNotSentReason(macName: "Studio", seconds: 10)
            == "Not sent: Studio was unreachable for more than 10 seconds. Send again when it's back.")
        let path = try #require(ChatSpokenCounts.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(String(format: de("mobile.agentChat.failure.rateLimited"), "Claude")
            == "Claude ist ausgelastet oder hat sein Limit erreicht. Versuche es gleich noch einmal oder wechsle das Modell.")
        #expect(String(format: de("mobile.agentChat.permission.execute"), "Claude") == "Claude möchte einen Befehl ausführen")
        #expect(de("mobile.agentChat.retry.waitingForCapacity") == "Warte auf Kapazität")
        #expect(de("Retry with another model") == "Mit anderem Modell wiederholen")
    }

    /// A tool group's summary ("Read 2 files, ran a command, and performed 1 other action") and the
    /// subagents' "2 running"/"Done" were English on a German phone though the Mac translates them
    /// (toolRun.*, summary.subagents.running): the phone's catalog carries the Mac's translations now.
    @MainActor @Test func runSummaryAndSubagentWordsComeFromTheMacsTranslations() throws {
        let read = { (id: String, path: String) in
            ACPToolCall(id: id, title: "Read", kind: .read, status: .completed, locations: [.init(path: path)])
        }
        let calls = [read("a", "a.rs"), read("b", "b.rs"),
                     ACPToolCall(id: "c", title: "ls", kind: .execute, status: .completed),
                     ACPToolCall(id: "d", title: "x", kind: .other, status: .completed)]
        #expect(MacToolRun.summary(calls) == "Read 2 files, ran a command, and performed 1 other action")
        #expect(AgentSubagent.State.running.label == "Running")
        let path = try #require(ChatSpokenCounts.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(de("mobile.agentChat.toolRun.serialAnd") == " und ")
        #expect(String(format: de("mobile.agentChat.toolRun.read.other"), 2) == "2 Dateien gelesen")
        #expect(String.localizedStringWithFormat(de("mobile.agentChat.toolRun.otherActions"), 1) == "1 weitere Aktion ausgeführt")
        #expect(String(format: de("mobile.agentChat.subagents.running"), 2) == "2 laufen")
        #expect(de("mobile.agentChat.subagents.state.completed") == "Fertig")
    }

    /// A fold's time was "1m 16s" built by hand: Latin digits and English units in every language.
    @Test func foldTimeIsTheLocalesNarrowDuration() {
        #expect(MacTurnFold.formatDuration(5_963_000) == "1h 39m 23s")
        #expect(MacTurnFold.formatDuration(76_000) == "1m 16s")
        #expect(MacTurnFold.formatDuration(60_000) == "1m")
        #expect(MacTurnFold.formatDuration(400) == "0s")
        let arabic = Duration.seconds(76).formatted(
            Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes, .seconds], width: .narrow).locale(Locale(identifier: "ar")))
        #expect(!arabic.contains("1m"))
    }
}
