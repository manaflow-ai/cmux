import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

/// Settings > Theme > Open Theme File opens the theme file in cmux beside the Settings tab, not in the
/// person's default editor (Lucas, 2026-12-07); the system open is only the fallback.
@MainActor @Suite struct SettingsThemeFileOpenerTests {
    @MainActor final class Shown {
        var urls: [URL] = []
    }

    @Test func anActiveThemeFileOpensInCmux() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "theme-file-opener-\(UUID().uuidString)", directoryHint: .isDirectory).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = ThemeFileSetting.url(named: "dusk", configDirectory: dir)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        let shown = Shown()
        // No cmux binary: the file exists, so nothing is exported and the CLI is never asked for.
        let opener = SettingsThemeFileOpener(
            cli: { nil }, settingsFile: { dir.appending(path: "cmux-next.json") },
            root: { .object(["appearance": .object(["themeFile": "dusk"])]) },
            beside: { { url in shown.urls.append(url); return true } })
        _ = try await opener.open()
        #expect(shown.urls == [file])
    }
}
