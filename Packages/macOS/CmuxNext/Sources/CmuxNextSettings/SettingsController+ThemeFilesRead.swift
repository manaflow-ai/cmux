import CmuxNextDesign
import Foundation

extension SettingsController {
    /// The theme files one load read: every file in the folder, and the active one applied.
    nonisolated struct ThemeFilesRead: Sendable {
        /// The root under the theme file.
        let base: JSONValue
        /// The root with the theme file applied.
        let applied: JSONValue
        let overlay: ThemeFileOverlay?
        /// The file's own density, unless a managed layer or the person's own density row (an exception) holds it.
        let density: DensityTokens?
        let activeSource: String?
        /// The text the applied overlay was read from: the active file's, or its last good text while
        /// the file does not parse. Nil when no file applies.
        let goodSource: String?
        let sources: [String: String]
        /// The overlay's, a name that is no theme file name, and a note at each key the file sets.
        let diagnostics: [SettingsDiagnostic]
        /// At most this many files are read for the list; the active one always is.
        static let listLimit = 200

        /// Reads the active theme file and, `listing`, every file in the folder (for the palette and
        /// previews). File I/O: off the main thread, except the launch read, which reads only the
        /// active file (as it reads cmux-next.json) so the first window draws in its look.
        init(_ root: JSONValue, configDirectory: URL, managed: Set<String>, lastGood: SettingsLoadInputs.ThemeFile?, listing: Bool) {
            base = root
            var sources: [String: String] = [:]
            if listing {
                for name in ThemeFileSetting.names(configDirectory: configDirectory).prefix(Self.listLimit) {
                    if let text = try? ThemeFileOverlay.source(named: name, configDirectory: configDirectory)?.get() { sources[name] = text }
                }
            }
            self.sources = sources
            let settingPath = ThemeFileSetting.configPath.joined(separator: ".")
            guard let name = ThemeFileSetting.name(in: root) else {
                overlay = nil
                density = nil
                activeSource = nil
                goodSource = nil
                applied = root
                diagnostics = root.value(at: ThemeFileSetting.configPath).map { _ in
                    [SettingsDiagnostic(kind: .invalidValue, path: settingPath,
                                        message: "expected a theme file name, such as \"tokyo\" for themes/tokyo.json")]
                } ?? []
                return
            }
            let source = sources[name].map { Result<String, any Error>.success($0) }
                ?? ThemeFileOverlay.source(named: name, configDirectory: configDirectory)
            let folder = ThemeFileSetting.folder(configDirectory: configDirectory)
            var overlay = ThemeFileOverlay(name: name, source: source, base: root, folder: folder)
            activeSource = try? source?.get()
            var good = overlay.isLoaded ? activeSource : nil
            // A save that does not parse keeps the file's last good text, with the problem noted.
            if overlay.isUnparsable, let lastGood, lastGood.name == name, let text = lastGood.source {
                let problems = overlay.diagnostics
                overlay = ThemeFileOverlay(name: name, source: .success(text), base: root, folder: folder)
                overlay.diagnostics += problems
                good = text
            }
            goodSource = good
            self.overlay = overlay
            // The keys the person changed over the file keep their own value (#44894).
            let exceptions = ThemeFileExceptionsSetting.keys(in: root)
            applied = overlay.applied(to: root, managed: managed.union(exceptions))
            // Each row the file sets says where its value comes from.
            let file = "\(ThemeFileSetting.folderName)/\(name).\(ThemeFileSetting.fileExtension)"
            // The file's own density is over both density rows, unless the person changed one over the file.
            density = overlay.density(under: managed.union(exceptions))
            let densityRows = density == nil ? [] : [DensitySetting.configPath, CustomDensitySelectionSetting.configPath]
                .filter { path in !overlay.values.contains { $0.path == path } }.map { $0.joined(separator: ".") }
            diagnostics = overlay.diagnostics + (overlay.values.map { $0.path.joined(separator: ".") } + densityRows)
                .filter { id in !managed.contains { $0 == id || id.hasPrefix($0 + ".") || $0.hasPrefix(id + ".") } }
                .map { id in
                    exceptions.contains(id)
                        ? SettingsDiagnostic(kind: .overThemeFile, path: id,
                                             message: "your value applies over the theme file's; Reset returns to the file's", file: file)
                        : SettingsDiagnostic(kind: .setByThemeFile, path: id,
                                             message: "set by the theme file; a change here applies over it", file: file)
                }
        }
    }
}
