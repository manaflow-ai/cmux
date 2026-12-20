// l10n-allow-file: test fixtures.
import Foundation
@testable import CmuxNextUpdater
import Testing

/// The native Updated card's change line says exactly what the React card says (UpdateSurfaces.tsx
/// `UpdatedCard`): the cases of webviews/test/updated-card-summary.test.tsx,
/// updated-card-full-change.test.ts, changelog-readable.test.ts and updated-notes-icons-copy.test.tsx,
/// with their expected strings, run against ``UpdatedCardWording`` and ``UpdatedCardText``.
struct UpdatedCardWordingTests {
    typealias W = UpdatedCardWording

    @Test func invalidPatternPreservesText() {
        let pattern = WordingPattern("(")
        let text = "Updated card: café 🚀"

        #expect(!pattern.test(text))
        #expect(pattern.first(text) == nil)
        #expect(pattern.matches(text).isEmpty)
        #expect(pattern.replacingAll(in: text, with: "changed") == text)
        #expect(pattern.replacingFirst(in: text, with: "changed") == text)
        #expect(pattern.split(text) == [text])
        #expect(pattern.replacingAll(in: "").isEmpty)
        #expect(pattern.split("") == [""])
    }

    // MARK: Fixtures (updated-card-summary.test.tsx)

    static func notes(_ build: String, _ items: [(title: String, pr: Int)]) -> ReleaseNotes {
        ReleaseNotes(version: 1, build: build, shortVersion: "1.0.0-nightly.\(build)", date: "2026-10-20", highlights: [],
                     changes: items.map { "\($0.title) (#\($0.pr))" },
                     items: items.map { ReleaseNotes.ChangeItem(title: $0.title, pr: $0.pr) })
    }

    /// Three nightlies after the installed one, newest first. The newest has one user-visible commit.
    static let span: [ReleaseNotes] = [
        notes("3940000000003", [
            ("cmux-next: enroll Computer Use after peer check", 101),
            ("ci: shard the gallery capture", 102),
        ]),
        notes("3940000000002", [
            ("cmux-next sidebar: groups made by automation take a palette color, not grey", 201),
            ("cmux-next sidebar: a click never drags", 202),
            ("test(next sidebar): the focus-loss drag test calls pointerFocusLost", 203),
            ("cmux NEXT: a New Tab page opens minimal by default", 204),
        ]),
        notes("3940000000001", [
            ("cmux-next sidebar: an 8 pt margin above the window's bottom edge", 301),
            ("cmux NEXT composer: Return steers a running turn", 302),
            ("fix(cmux-next): the terminal keeps its scrollback after a relaunch", 303),
            ("chore(next): base autofix at 659726b04ea9", 304),
        ]),
    ]

    static func highlights(_ items: [UpdateHighlights.Item], source: UpdateHighlights.Source = .summary) -> UpdateHighlights {
        var data = UpdateHighlights(version: "1.0.0-nightly.3940000000003", build: "3940000000003",
                                    fromVersion: "1.0.0-nightly.3930000000000", fromBuild: "3930000000000", notes: nil, appcast: nil)
        data.source = source
        data.language = "en"
        data.items = items
        data.rest = nil
        data.moreCount = 0
        return data
    }

    static let hostItems = [
        UpdateHighlights.Item(id: "summary-0", title: "Enroll Computer Use after peer check", summary: nil, category: .improved),
    ]

    static let generic = WhatsNewDocument.Entry(
        id: "fixes-and-improvements", category: .improved, title: "Fixes and improvements",
        summary: "This build brings fixes and improvements. The link lists every change in it.")

    static func areaLabel(_ area: UpdatedCardWording.Area) -> String {
        UpdaterStrings.format("updater.updatedCard.areaLabel", "%@:", UpdatedCardText.areaName(area))
    }

    // MARK: The card's line (updated-card-summary.test.tsx)

    @Test func theCardSummarizesEverySkippedNightlyByAreaNotTheNewestSubject() {
        let text = UpdatedCardText(Self.highlights(Self.hostItems), background: false, span: Self.span, spanLoaded: true)
        // The change in full, never cut at its first clause (u51892: "we need to show everything").
        #expect(text.area == Self.areaLabel(.sidebar))
        #expect(text.line == "groups made by automation take a palette color, not grey")
        #expect(!text.line.contains("shard") && !text.line.contains("autofix"))
    }

    @Test func withoutTheSpansNotesTheCardStillGroupsTheHostsChanges() {
        let text = UpdatedCardText(Self.highlights([
            .init(id: "a", title: "Sidebar groups take a palette color", summary: nil, category: .improved),
            .init(id: "b", title: "A click in the sidebar never drags", summary: nil, category: .fixed),
            .init(id: "c", title: "Enroll Computer Use after peer check", summary: nil, category: .improved),
        ]), background: false)
        #expect(text.area == Self.areaLabel(.sidebar))
        #expect(text.line == "sidebar groups take a palette color")
    }

    @Test func anUpdateWithOnlyInternalWorkSaysMaintenanceAndFixes() {
        let text = UpdatedCardText(Self.highlights([], source: .none), background: false,
                                   span: [Self.notes("3940000000004", [("ci: shard the gallery capture", 401)])], spanLoaded: true)
        #expect(text.area == nil)
        #expect(text.line == "Maintenance and fixes")
    }

    @Test func aBuildWhoseWhatsNewIsTheGenericEntryShowsItsRealTopChange() {
        var build = Self.notes("3940000000005", [
            ("cmux-next sidebar: groups made by automation take a palette color, not grey", 501),
            ("ci: shard the gallery capture", 502),
        ])
        build.whatsNew = WhatsNewDocument(version: "3940000000005", channel: .nightly, date: "2026-10-20",
                                          headline: "Fixes and improvements", entries: [Self.generic])
        let host = [UpdateHighlights.Item(id: Self.generic.id, title: "Fixes and improvements",
                                          summary: "This build brings fixes and improvements. The link lists every change in it.",
                                          category: .improved)]
        let text = UpdatedCardText(Self.highlights(host, source: .whatsNew), background: false, span: [build], spanLoaded: true)
        #expect(text.area == Self.areaLabel(.sidebar))
        #expect(text.line == "groups made by automation take a palette color, not grey")
        #expect(!text.line.lowercased().contains("fixes and improvements"))
    }

    @Test func beforeTheSpanLoadsTheHostsGenericEntryIsNotAChange() {
        let host = [UpdateHighlights.Item(id: Self.generic.id, title: "Fixes and improvements",
                                          summary: "This build brings fixes and improvements. The link lists every change in it.",
                                          category: .improved)]
        let text = UpdatedCardText(Self.highlights(host, source: .whatsNew), background: false)
        #expect(text.area == nil)
        #expect(text.line == "What's new in this build")
    }

    /// An empty span that has not loaded is the host's items, never "Maintenance and fixes".
    @Test func maintenanceShowsOnlyOnceTheSpanLoaded() {
        let text = UpdatedCardText(Self.highlights([]), background: false, span: [], spanLoaded: false)
        #expect(text.line == "What's new in this build")
        let loaded = UpdatedCardText(Self.highlights([]), background: false, span: [], spanLoaded: true)
        #expect(loaded.line == "Maintenance and fixes")
    }

    // MARK: Summary ordering (updateSummary.ts summarize)

    /// Named areas first, then by how many changes each has, then the first seen; at most three rows.
    @Test func summaryRowsPutNamedAreasFirstThenCountThenFirstSeen() {
        let summary = W.summarizeUpdate(Self.span, language: "en")
        #expect(summary.rows.map(\.area) == [.sidebar, .newTab, .composer])
        #expect(summary.rows[0].phrases == ["groups made by automation take a palette color", "a click never drags"])
        #expect(summary.rows[0].full == ["groups made by automation take a palette color, not grey", "a click never drags"])
        // Seven readable changes, four listed.
        #expect(summary.more == 3)
    }

    @Test func aChangeNoAreaNamesRowsUnderItsGroup() {
        let summary = W.summarizeHighlights(Self.highlights(Self.hostItems))
        #expect(summary.rows.count == 1)
        #expect(summary.rows[0].area == nil)
        #expect(summary.rows[0].category == .improved)
        #expect(summary.rows[0].full == ["Enroll Computer Use after peer check"])
        let text = UpdatedCardText(Self.highlights(Self.hostItems), background: false)
        #expect(text.area == UpdaterStrings.format("updater.updatedCard.areaLabel", "%@:", UpdatedCardText.area(.improved)))
        #expect(text.line == "Enroll Computer Use after peer check")
    }

    // MARK: fullPhrase (updated-card-full-change.test.ts)

    @Test func aChangeLongerThanOneClauseReadsInFullCasedAsItsPhrase() {
        let title = "Fix the glass on the settings panels, so toggles read on bright wallpapers"
        let row = W.summarizeHighlights(Self.highlights([.init(id: "a", title: title, summary: nil, category: .fixed)])).rows[0]
        #expect(row.area == .settings)
        #expect(row.phrases[0].count < row.full[0].count)
        #expect(row.phrases == ["fix the glass on the settings panels"])
        #expect(row.full == ["fix the glass on the settings panels, so toggles read on bright wallpapers"])
        #expect(row.full[0].first == row.phrases[0].first)
    }

    @Test func aShortChangeIsTheSameInFullAsItsPhrase() {
        let row = W.summarizeHighlights(Self.highlights([
            .init(id: "a", title: "Groups in the sidebar take a palette color", summary: nil, category: .fixed),
        ])).rows[0]
        #expect(row.full == row.phrases)
    }

    @Test func theFullChangeDropsItsClosingPeriodAndKeepsACapitalTheSubjectWrote() {
        let change = W.Change(title: "Return steers a running turn.", category: .improved, area: .composer,
                              raw: "cmux NEXT composer: Return steers a running turn.")
        let short = W.phrase(change, english: true)
        #expect(short == "Return steers a running turn")
        #expect(W.fullPhrase(change, short: short ?? "") == "Return steers a running turn")
    }

    // MARK: areaOf (areas.ts; updated-notes-icons-copy.test.tsx AREA_TITLES)

    @Test func everyAreaIsNamedByItsWords() {
        let titles: [(String, UpdatedCardWording.Area)] = [
            ("Sidebar rows open faster", .sidebar), ("New tab opens faster", .newTab), ("Composer opens faster", .composer),
            ("Cloud opens faster", .cloud), ("Agent chat opens faster", .agentChat), ("Home opens faster", .home),
            ("Tabs open faster", .tabs), ("Terminal opens faster", .terminal), ("Browser opens faster", .browser),
            ("Command palette opens faster", .palette), ("Settings open faster", .settings),
            ("What's new opens faster", .updates), ("Shortcuts respond faster", .keyboard), ("Panes open faster", .panes),
            ("Windows open faster", .windows),
        ]
        for (title, area) in titles { #expect(W.areaOf(title) == area, "\(title)") }
        #expect(W.areaOf("Enroll Computer Use after peer check") == nil)
        // A subject's own area label is matched first.
        #expect(W.areaOf("a click never drags", label: "sidebar") == .sidebar)
        #expect(W.changeArea("cmux-next sidebar: a click never drags") == "sidebar")
        #expect(W.changeArea("fix(sidebar): rows keep their order") == "sidebar")
        #expect(W.changeArea("cmux NEXT: a New Tab page opens minimal by default") == nil)
        #expect(W.changeArea("fix(cmux-next): the terminal keeps its scrollback after a relaunch") == nil)
    }

    // MARK: plainChange (updated-notes-icons-copy.test.tsx)

    @Test func leosTwoRowsReadAsWhatChangedForThePerson() {
        #expect(W.plainChange("Redesign Cloud connection gates with human targets", detail: nil, language: "en")?.title
            == "Cloud connects with clearer status")
        #expect(W.plainChange("The plan's Loading... waits 1 s, as the page's first read does", detail: nil, language: "en")?.title
            == "Plans no longer flash a loading state")
    }

    @Test func builderLinesFoldAwayImperativesReadPastOtherLanguagesStay() {
        #expect(W.plainChange("Avoid duplicate base archive pathspec", detail: nil, language: "en") == nil)
        #expect(W.plainChange("Coalesce activity bridge state pushes", detail: nil, language: "en") == nil)
        #expect(W.plainChange("Cmux NEXT perf-palette2: a color-only theme change rebuilds no terminal cells", detail: nil,
                              language: "en") == nil)
        #expect(W.plainChange("Fix the tab bar jumping on close", detail: nil, language: "en")?.title
            == "Fixed the tab bar jumping on close")
        // The card's line keeps the page's own words (past: false).
        #expect(W.plainChange("Fix the tab bar jumping on close", detail: nil, language: "en", past: false)?.title
            == "Fix the tab bar jumping on close")
        #expect(W.plainChange(#"A folded long thought reads "Thought for 12s""#, detail: nil, language: "en")?.title
            == #"A folded long thought reads "Thought for 12s""#)
        #expect(W.plainChange("Cloud-Verbindung neu gestaltet", detail: nil, language: "de")?.title == "Cloud-Verbindung neu gestaltet")
    }

    /// A line only a builder reads never leads the card; it still counts in "+N more".
    @Test func aBuilderLineNeverLeadsTheCard() {
        let summary = W.summarizeHighlights(Self.highlights([
            .init(id: "a", title: "Coalesce activity bridge state pushes", summary: nil, category: .improved),
            .init(id: "b", title: "Fix the tab bar jumping on close", summary: nil, category: .fixed),
        ]))
        #expect(summary.rows.map(\.full) == [["fix the tab bar jumping on close"]])
        #expect(summary.more == 1)
    }

    // MARK: readableChange (changelog-readable.test.ts)

    @Test func readableChangeTitles() {
        #expect(W.readableChange("cmux NEXT perf-split: snapshot sources name a new pane's first runs (cx-8w027.14)")
            == .init(title: "Snapshot sources name a new pane's first runs", isInternal: true, group: .changed))
        #expect(W.readableChange("cmux-next strip: a moving column keeps the larger traffic-light inset until it rests")
            == .init(title: "A moving column keeps the larger traffic-light inset until it rests", isInternal: false, group: .changed))
        #expect(W.readableChange("fix(ci): pin the runner").isInternal)
        #expect(W.readableChange("perf-gate: a switch budget of 0 sidebar row configures (cx-8w027.17)").isInternal)
        #expect(W.readableChange("test(cmux-next): CSI 996 reports dark").isInternal)
        #expect(W.readableChange("fix(cmux-next): restore workspace title motion tunable").title == "Restore workspace title motion tunable")
        let crash = W.readableChange("fix: crash: closing the last tab no longer quits the window")
        #expect(crash.title == "Closing the last tab no longer quits the window" && !crash.isInternal)
        #expect(!W.readableChange("fix: GitHub sign-in works on macOS with iCloud Keychain").isInternal)
        #expect(W.readableChange("fix: the sidebar reads workspace.title again").isInternal)
        #expect(W.readableChange("acpmux test: Ctrl-B after an adoption waits for the restored turn").isInternal)
        #expect(W.readableChange("fix(acpmux): a log read pages within a byte limit; raw Claude stream events are not logged").isInternal)
        #expect(W.readableChange("fix(cmux-git): a submodule whose .git points nowhere is skipped with newer git too").isInternal)
        #expect(!W.readableChange("fix(acpmux): the queue band is glass and one tone with its fold").isInternal)
        #expect(!W.readableChange("Agent chat: new lines in the composer leave the transcript's scrollbar still").isInternal)
    }

    @Test func toolNamePRNumberAndHistoryRepairCommitsAreInternal() {
        for subject in [
            "cmux-next: export-backdrop-art reads each entry's subject box and exports it",
            "cmux-next media: tour uploads stop naming the PR as #N",
            "fix(cmux-next): restore the URL chip hover card styles lost in the Chief Dock squash",
            "fix(cmux-next): restore #21369 and #21384, undone by the Chief Dock squash",
            "fix(changelog): validate release headings within their day (#25533)",
            "Validate release headings within their day",
            "ci(changelog): validate nightly notes before publication (#25518)",
            "cx-oy6yl: Repair base release-notary fixtures and highlight metadata (#25272)",
            "What's New: the persistent goals highlight fits the validator",
            "fix(release-notes): the digest keeps its period",
            "fix(appcast): every item carries its notes link",
            "fix: encode snapshot cutoff for Postgres",
            "fix: make env projection explicit",
            "fix(security): gate all provider allocations (cloud-3)",
            "fix: repair credential plumbing",
            "fix: feat-cmux-next base reds in react-apps-check and cmux-next checks",
            "cmux-next: compile fixes (replay entry shadowing Location trail content name)",
        ] {
            #expect(W.readableChange(subject).isInternal, "\(subject)")
        }
    }

    @Test func hyphenatedNamesSmallNumbersAndUserFacingLinesStayNews() {
        for subject in [
            "fix(cmux-next): keep the sidebar up-to-date after a rename",
            "feat(cmux-next): drag-and-drop a file into a terminal",
            "feat: side-by-side diffs in the review pane",
            "feat(cmux-next): two-finger-swipe goes back in the browser",
            "feat(cmux-next): cmd-shift-t reopens the last closed tab",
            "feat(cmux-next): do-not-disturb holds notifications while you present",
            "fix(cmux-next): the pop-up-menu closes on Escape",
            "feat(cmux-next): a follow-up-question chip under each answer",
            "feat(cmux-next): per-tab-zoom remembers each tab's zoom",
            "fix(cmux-next): utf-8-encoded file names open",
            "fix(cmux-next): the #1 crash on wake is gone",
            "feat(cmux-next): tabs #1 to #9 have shortcuts",
            "feat(cmux-next): squash commits from the review pane",
            "feat(cmux-next): end-to-end-encrypted sync of settings",
            "fix(cmux-next): right-to-left-text lines wrap correctly",
            "feat(cmux-next): side-by-side-diff view for changed files",
            "feat: a naïve-mode-switch for the prompt",
            "What's New: every change with a clip shows it whole, beside its caption (#25135)",
            "cmux NEXT composer: click outside releases focus (#24896)",
            "fix(updater): staged updates stay replaceable until the restart",
            "feat: add a searchable changelog page",
            "fix(next): release headings show the day they belong to",
            "fix: tabs keep their position after restart",
        ] {
            #expect(!W.readableChange(subject).isInternal, "\(subject)")
        }
    }

    @Test func trackerReferencesAndBrandsReadCleanly() {
        let named = W.readableChange("cmux-next: workspace name source and revision, like tab names (hq#1957)")
        #expect(named.title == "Workspace name source and revision, like tab names" && !named.isInternal)
        #expect(W.readableChange("cmux-next: the stage log keeps its first 16 and newest 32 entries (review)").title
            == "The stage log keeps its first 16 and newest 32 entries")
        #expect(W.readableChange("fix: foo (a123)").title == "Foo")
        #expect(W.readableChange("fix: foo (é#123)").title == "Foo")
        let mac = W.readableChange("fix: macOS 26 window shadows match the system")
        #expect(mac.title == "macOS 26 window shadows match the system" && !mac.isInternal)
        #expect(!W.readableChange("MacOS 26 window shadows match the system").isInternal)
        #expect(W.readableChange("iPhone pairing shows the Mac's name").title == "iPhone pairing shows the Mac's name")
    }

    @Test func shortTitlesEndAtTheFirstClause() {
        #expect(W.shortTitle("Restore the sidebar width, the window frame, and the selected tab after a relaunch of the app")
            == "Restore the sidebar width")
        #expect(W.shortTitle("Pinned tabs stay put and, when the strip scrolls past the end of the window, snap back") == nil)
        #expect(W.shortTitle("Terminals in the keep-alive band keep drawing, so a column scrolled in is never blank")
            == "Terminals in the keep-alive band keep drawing")
        #expect(W.shortTitle("An agent page that never paints drops its loading spinner after 8 s") == nil)
        #expect(W.shortTitle("A tab dropped on a strip lands by the pointer") == "A tab dropped on a strip lands by the pointer")
    }

    // MARK: readableChanges (changelog-readable.test.ts)

    static func item(_ title: String, pr: Int?, isInternal: Bool? = nil) -> UpdatedCardWording.Item {
        .init(title: title, raw: title, label: nil, pr: pr, isInternal: isInternal, description: nil)
    }

    @Test func aRevertedChangeDropsAndAPullRequestReadsAsItsHumanCommit() {
        let result = W.readableChanges([
            Self.item("Fix tab drag", pr: 1),
            Self.item(#"Revert "Fix tab drag (#1)""#, pr: 2),
            Self.item("test(cmux-next): sidebar order", pr: 3),
            Self.item("fix: sidebar rows keep their order", pr: 3),
            Self.item("ci: pin the runner", pr: 4),
        ])
        #expect(result.changes.map(\.title) == ["Sidebar rows keep their order"])
        #expect(result.changes.map(\.pr) == [3])
        #expect(result.internalCount == 1)
    }

    @Test func aChangeTheNotesMarkInternalStaysOut() {
        let result = W.readableChanges([
            Self.item("Headings of one day stay in order", pr: 1, isInternal: true),
            Self.item("fix(sidebar): rows keep their order", pr: 2),
        ])
        #expect(result.changes.map(\.title) == ["Rows keep their order"])
        #expect(result.internalCount == 1)
        #expect(result.hidden.map(\.title) == ["Headings of one day stay in order"])
    }
}
