import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Observation
import Testing

/// Verifies that `SettingsController.loaded(_:)` isolates unrelated key-path readers so an edit
/// to one key in `cmux-next.json` wakes only the observers of that key path, not every other
/// migrated settings reader (bookmarks bar, agent cursor, hibernation, keep-awake, hang reports).
@MainActor @Suite struct SettingsLoadedIsolationTests {
    private nonisolated final class WakeFlags: Sendable {
        private let state = Mutex<Set<String>>([])
        var woken: Set<String> { state.withLock { $0 } }
        func fire(_ name: String) { _ = state.withLock { $0.insert(name) } }
        func reset() { state.withLock { $0.removeAll() } }
    }

    @Test func editingOneSettingWakesOnlyMatchingLoadedKeyPathReaders() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "settings-loaded-iso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "cmux-next.json")
        try Data("{}".utf8).write(to: file)

        let settings = SettingsController(
            writer: TestSettingsWriter(),
            registry: ActionRegistry(catalog: []),
            design: DesignSettings(),
            fileURL: file,
            managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
            managedWatchFiles: []
        )
        await settings.reload()

        let initialKeepAwake = settings.loaded(\.sessions.keepAwakeForCommands)
        let initialBookmarksBar = settings.loaded(\.browserShowBookmarksBar)
        let initialHangReports = settings.loaded(\.hangReports)

        let wakes = WakeFlags()
        func armAll() {
            withObservationTracking { _ = settings.loaded(\.browserShowBookmarksBar) } onChange: { wakes.fire("bookmarksBar") }
            withObservationTracking { _ = settings.loaded(\.browserShowAgentCursor) } onChange: { wakes.fire("agentCursor") }
            withObservationTracking { _ = settings.loaded(\.browserHibernation) } onChange: { wakes.fire("hibernation") }
            withObservationTracking { _ = settings.loaded(\.feedGitHub) } onChange: { wakes.fire("feedGitHub") }
            withObservationTracking { _ = settings.loaded(\.hangReports) } onChange: { wakes.fire("hangReports") }
            withObservationTracking { _ = settings.loaded(\.navigationHistoryScope) } onChange: { wakes.fire("historyScope") }
            withObservationTracking { _ = settings.loaded(\.sessions.keepAwakeForCommands) } onChange: { wakes.fire("keepAwakeForCommands") }
            withObservationTracking { _ = settings.loaded(\.sidebarSections.showsTips) } onChange: { wakes.fire("showsTips") }
        }

        // 1. Edit only `diagnostics.hangReports`: only `hangReports` wakes.
        armAll()
        try Data(#"{"diagnostics":{"hangReports":\#(!initialHangReports)}}"#.utf8).write(to: file)
        await settings.reload()
        #expect(settings.loaded(\.hangReports) == !initialHangReports)
        #expect(wakes.woken == ["hangReports"])

        // 2. Edit only `sessions.keepAwakeForCommands`: only `keepAwakeForCommands` wakes.
        wakes.reset()
        armAll()
        try Data(#"{"diagnostics":{"hangReports":\#(!initialHangReports)},"sessions":{"keepAwakeForCommands":\#(!initialKeepAwake)}}"#.utf8).write(to: file)
        await settings.reload()
        #expect(settings.loaded(\.sessions.keepAwakeForCommands) == !initialKeepAwake)
        #expect(wakes.woken == ["keepAwakeForCommands"])

        // 3. Edit only `browser.showBookmarksBar`: only `bookmarksBar` wakes.
        wakes.reset()
        armAll()
        try Data(#"{"diagnostics":{"hangReports":\#(!initialHangReports)},"sessions":{"keepAwakeForCommands":\#(!initialKeepAwake)},"browser":{"showBookmarksBar":\#(!initialBookmarksBar)}}"#.utf8).write(to: file)
        await settings.reload()
        #expect(settings.loaded(\.browserShowBookmarksBar) == !initialBookmarksBar)
        #expect(wakes.woken == ["bookmarksBar"])
    }
}
