import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextPages
@testable import CmuxNextSettings
import Foundation
import Testing

/// Leo, 2026-12-10: "for wallpaper selection potentially we want to go or be able to fall back to the
/// actual findr that's native." `cmux.settings.backdrop.image.finder` asks the native panel for a folder
/// or a picture: a folder shuffles (`folder:<path>`, written by the person, so the settings owner
/// records the replaced background in the recents), a picture goes through the same copy-and-use path
/// as the cmux picker's, and a cancel writes nothing.
@MainActor @Suite struct BackdropFinderFallbackTests {
    @Test func aFolderShufflesAPictureIsUsedACancelWritesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-finder-\(UUID().uuidString)", isDirectory: true)
        let own = root.appendingPathComponent("Backgrounds", isDirectory: true)
        let wallpapers = root.appendingPathComponent("Wallpapers", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wallpapers, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let picture = wallpapers.appendingPathComponent("Harbor.png")
        try Data(repeating: 1, count: 10).write(to: picture)
        let url = root.appendingPathComponent("cmux.json")
        try Data("{}".utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(),
                                          fileURL: url, managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()

        var answers: [URL?] = [wallpapers, picture, nil]
        var used: [URL] = []
        let provider = BackdropImagesPageProvider(images: BackdropUserImages(folder: own),
                                                  use: { used.append($0); return "file:\($0.path)" },
                                                  settings: settings,
                                                  pickInFinder: { answers.removeFirst() })
        let call = { try await provider.call(BackdropImagesPageProvider.prefix + "finder", params: [:], context: PageCallContext(page: "cmux.settings")) }
        let background = { settings.snapshot.root.value(at: BackdropSelectionSetting.configPath)?.stringValue }

        let folder = try await call()
        let shuffled = BackdropSelectionSetting.folderPrefix + wallpapers.standardizedFileURL.path
        #expect(folder["kind"]?.stringValue == "folder")
        #expect(folder["id"]?.stringValue == shuffled)
        #expect(background() == shuffled)
        #expect(used.isEmpty)

        let image = try await call()
        #expect(image["kind"]?.stringValue == "image")
        #expect(image["id"]?.stringValue == "file:\(picture.path)")
        #expect(used == [picture])

        let cancelled = try await call()
        #expect(cancelled["id"] == .null)
        #expect(used == [picture])
        #expect(background() == shuffled)
    }

    @Test func withoutAPanelTheOpIsUnavailable() async throws {
        let provider = BackdropImagesPageProvider(images: BackdropUserImages(folder: FileManager.default.temporaryDirectory),
                                                  use: { "file:\($0.path)" })
        await #expect(throws: PageError.self) {
            try await provider.call(BackdropImagesPageProvider.prefix + "finder", params: [:], context: PageCallContext(page: "cmux.settings"))
        }
    }
}
