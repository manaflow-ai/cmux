import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// Chrome `PrefChangeRegistrar`-style per-key slices on `SettingsController`:
/// an unrelated setting write must not wake subscribers watching another key.
@MainActor @Suite(.serialized) struct SettingsPrefSlicesTests {
    private func makeSettings(home: URL) async throws -> SettingsController {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data("{}".utf8).write(to: url)
        let settings = SettingsController(
            writer: TestSettingsWriter(),
            registry: .standard(),
            design: DesignSettings(),
            fileURL: url,
            managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
            managedWatchFiles: []
        )
        await settings.reload()
        return settings
    }

    @Test func unrelatedSettingWriteDoesNotWakeKeyObserverOrSlice() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-pref-slices-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await makeSettings(home: home)

        var bookmarkCallbacks: [Bool] = []
        let registrar = SettingsPrefRegistrar()
        registrar.onChange(settings, \.browserShowBookmarksBar) { shown in
            bookmarkCallbacks.append(shown)
        }
        #expect(bookmarkCallbacks.count == 1)

        var sliceWakes = 0
        let (_, later) = ObservationStream.current({ settings.prefs.slice(\.browserShowBookmarksBar) })
        let streamTask = Task { @MainActor in
            for await _ in later { sliceWakes += 1 }
        }
        defer { streamTask.cancel() }

        // Mutate an unrelated key: neither callback nor ObservationStream slice should wake.
        try await settings.setSetting(at: AgentCursorSetting.configPath, to: .bool(false), by: .user)
        await Task.yield()
        await Task.yield()
        #expect(bookmarkCallbacks.count == 1)
        #expect(sliceWakes == 0)

        // Mutate the observed key: both fire once with the new value.
        let target = !settings.prefs.slice(\.browserShowBookmarksBar)
        try await settings.setSetting(at: BookmarksBarSetting.configPath, to: .bool(target), by: .user)
        await Task.yield()
        await Task.yield()
        #expect(bookmarkCallbacks.count == 2)
        #expect(bookmarkCallbacks.last == target)
        #expect(sliceWakes == 1)

        // Dropping the registrar stops future deliveries.
        registrar.removeAll()
        try await settings.setSetting(at: BookmarksBarSetting.configPath, to: .bool(!target), by: .user)
        #expect(bookmarkCallbacks.count == 2)
    }

    @Test func livePreviewUpdatesAppliedSliceWithoutWakingLoadedSlice() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-pref-preview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await makeSettings(home: home)
        let descriptor = try #require(SettingsSchema.all.first { $0.path == BookmarksBarSetting.configPath })

        var loadedSeen: [Bool] = []
        var appliedSeen: [Bool] = []
        let t1 = settings.prefs.onChange(\.browserShowBookmarksBar) { loadedSeen.append($0) }
        let t2 = settings.prefs.onAppliedChange(\.browserShowBookmarksBar) { appliedSeen.append($0) }
        defer { t1.cancel(); t2.cancel() }

        let flipped = !settings.prefs.slice(\.browserShowBookmarksBar)
        #expect(settings.preview(descriptor, .bool(flipped)))
        #expect(loadedSeen.count == 1)
        #expect(appliedSeen == [!flipped, flipped])

        settings.endPreview()
        #expect(loadedSeen.count == 1)
        #expect(appliedSeen == [!flipped, flipped, !flipped])
    }

    @Test func reentrantSliceAccessAndRegistrationDuringChangeCallbackDoesNotTrap() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-pref-reentrant-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await makeSettings(home: home)

        var reentrantValues: [Bool] = []
        var nestedToken: SettingsPrefToken?
        let t1 = settings.prefs.onChange(\.browserShowBookmarksBar) { shown in
            // Reentrantly read another slice AND register a new callback while refresh() is delivering.
            _ = settings.prefs.slice(\.browserShowAgentCursor)
            _ = settings.prefs.appliedSlice(\.browserShowBookmarksBar)
            if nestedToken == nil {
                nestedToken = settings.prefs.onChange(\.browserShowBookmarksBar) { reentrantValues.append($0) }
            }
            reentrantValues.append(shown)
        }
        defer { t1.cancel(); nestedToken?.cancel() }

        let target = !settings.prefs.slice(\.browserShowBookmarksBar)
        try await settings.setSetting(at: BookmarksBarSetting.configPath, to: .bool(target), by: .user)
        #expect(reentrantValues.contains(target))
    }
}
