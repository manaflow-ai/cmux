import Foundation

extension SettingsController {
    /// Watches the theme file `name` (every save style, as cmux-next.json) and the folder (a file
    /// added, renamed or removed); either reloads. Nil watches the folder only.
    func watchThemeFiles(named name: String?) {
        themeWatchers?.watchers.forEach { $0.stop() }
        let directory = file.url.deletingLastPathComponent()
        let urls = [ThemeFileSetting.folder(configDirectory: directory)] + (name.map { [ThemeFileSetting.url(named: $0, configDirectory: directory)] } ?? [])
        let watchers = urls.map { url in
            ConfigFileWatcher(url: url) { [weak self, timeline = reloadTimeline] in
                timeline.watcherFired()
                Task { @MainActor in self?.requestReload() }
            }
        }
        watchers.forEach { $0.start(reportInitialChange: false) }
        themeWatchers = (name, watchers)
    }
}
