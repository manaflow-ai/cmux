import AppKit
@testable import CmuxNextAgentLanes
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing

/// Before/after visual gallery for chat Snooze + Settle/Complete in light and dark mode:
/// active rows (with woken unread indicator), Snoozed fold (timed + until-needed), Done fold
/// (PR merged, PR closed, manual), and all folds together.
/// Artifact `snooze-settle-gallery.tar` (`CMUX_TEST_REQUIRE_GUI=1`).
@MainActor @Suite(.serialized, .closesItsWindows) struct AASnoozeSettleGalleryTests {
    static let now = Date()
    static let codex = SidebarItemInfo.agentBrand(forHarness: "codex")
    static let claude = SidebarItemInfo.agentBrand(forHarness: "claude")

    static let activeEntries: [SidebarPriorityEntry] = [
        SidebarPriorityEntry(
            id: "ask-1", title: "Run database migration?", project: "api",
            preview: "Wants to run: bun run db:migrate", state: .needsYou, brand: codex
        ),
        SidebarPriorityEntry(
            id: "woke-1", title: "Fix flaky OAuth callback", project: "web",
            preview: "Snooze ended — ready for your review.", state: .done,
            unread: true, wokeFromSnooze: true, brand: claude
        ),
        SidebarPriorityEntry(
            id: "run-1", title: "Port snooze loop to Rust", project: "cmux",
            preview: "Editing hub/snooze.rs", state: .working(since: now.addingTimeInterval(-8 * 60)), brand: claude
        ),
        SidebarPriorityEntry(
            id: "idle-1", title: "Keep open for release tracking", project: "docs",
            preview: "Release checklist ready", state: .idle, neverSettle: true, brand: codex
        ),
    ]

    static let snoozedRows: [SidebarSnoozedChat] = [
        SidebarSnoozedChat(
            id: "snz-1", title: "Refactor billing webhooks", project: "api",
            until: now.addingTimeInterval(45 * 60), untilNeeded: false
        ),
        SidebarSnoozedChat(
            id: "snz-2", title: "Long CI bisect on macOS", project: "cmux",
            until: nil, untilNeeded: true
        ),
    ]

    static let doneRows: [SidebarArchivedChat] = [
        SidebarArchivedChat(
            id: "done-1", title: "Add dark mode contrast check", project: "web",
            archivedAt: now.addingTimeInterval(-25 * 60), settledReason: "merged"
        ),
        SidebarArchivedChat(
            id: "done-2", title: "Experiment: alternate tab strip", project: "app",
            archivedAt: now.addingTimeInterval(-2 * 3600), settledReason: "closed"
        ),
        SidebarArchivedChat(
            id: "done-3", title: "Clean up stale fixtures", project: "cmux",
            archivedAt: now.addingTimeInterval(-4 * 3600), settledReason: "manual"
        ),
    ]

    static let archivedRows: [SidebarArchivedChat] = [
        SidebarArchivedChat(
            id: "arch-1", title: "Old prototype notes", project: "docs",
            archivedAt: now.addingTimeInterval(-26 * 3600)
        ),
    ]

    static func variants() -> [(String, SidebarPriorityPanel)] {
        [
            ("before-active", SidebarPriorityPanel(
                entries: activeEntries.map {
                    var e = $0; e.wokeFromSnooze = false; return e
                },
                archived: SidebarArchivedChats(count: archivedRows.count, rows: [], folded: true)
            )),
            ("after-active-folds-collapsed", SidebarPriorityPanel(
                entries: activeEntries,
                snoozed: SidebarSnoozedChats(count: snoozedRows.count, rows: [], folded: true),
                done: SidebarArchivedChats(count: doneRows.count, rows: [], folded: true),
                archived: SidebarArchivedChats(count: archivedRows.count, rows: [], folded: true)
            )),
            ("after-snoozed-open", SidebarPriorityPanel(
                entries: activeEntries,
                snoozed: SidebarSnoozedChats(count: snoozedRows.count, rows: snoozedRows, folded: false),
                done: SidebarArchivedChats(count: doneRows.count, rows: [], folded: true),
                archived: SidebarArchivedChats(count: archivedRows.count, rows: [], folded: true)
            )),
            ("after-done-open", SidebarPriorityPanel(
                entries: activeEntries,
                snoozed: SidebarSnoozedChats(count: snoozedRows.count, rows: [], folded: true),
                done: SidebarArchivedChats(count: doneRows.count, rows: doneRows, folded: false),
                archived: SidebarArchivedChats(count: archivedRows.count, rows: [], folded: true)
            )),
            ("after-all-folds-open", SidebarPriorityPanel(
                entries: activeEntries,
                snoozed: SidebarSnoozedChats(count: snoozedRows.count, rows: snoozedRows, folded: false),
                done: SidebarArchivedChats(count: doneRows.count, rows: doneRows, folded: false),
                archived: SidebarArchivedChats(count: archivedRows.count, rows: archivedRows, folded: false)
            )),
        ]
    }

    @Test func galleryVariantsPopulateAllFolds() {
        let map = Dictionary(uniqueKeysWithValues: Self.variants())
        #expect(map["after-snoozed-open"]?.snoozed.rows.count == 2)
        #expect(map["after-done-open"]?.done.rows.count == 3)
        #expect(map["after-all-folds-open"]?.archived.rows.count == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderSnoozeSettleGallery() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "snooze-settle-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (name, panel) in Self.variants() {
            for dark in [true, false] {
                let image = try AACodexPriorityGalleryTests.render(panel, dark: dark)
                try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: "\(name)-\(dark ? "dark" : "light").png"))
            }
        }
        for dark in [true, false] {
            let image = try Self.renderCustomSnoozeSheet(dark: dark)
            try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: "after-custom-snooze-sheet-\(dark ? "dark" : "light").png"))
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "snooze-settle-gallery.tar", "snooze-settle-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }

    static func renderCustomSnoozeSheet(dark: Bool) throws -> CGImage {
        let sheet = CustomSnoozeSheet(chatTitle: "Refactor billing webhooks") { _ in }
        let window = try #require(sheet.sheetWindow)
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let theme = dark ? "Soft Blue" : "Soft Blue Light"
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let root = try #require(window.contentView)
        root.wantsLayer = true
        root.appearance = window.appearance
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.root(root)
        root.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor
        window.orderFrontRegardless()
        for view in AANestedGroupsGalleryTests.all(root) { view.layoutSubtreeIfNeeded(); view.needsDisplay = true; view.displayIfNeeded() }
        CATransaction.flush()
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        return try #require(rep.cgImage)
    }
}
