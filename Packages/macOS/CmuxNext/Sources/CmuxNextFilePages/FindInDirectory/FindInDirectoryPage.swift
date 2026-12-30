import AppKit
public import Foundation
import CmuxNextActions
public import CmuxNextPalette
import CmuxNextCompat
package import CmuxNextFilesUI
import CmuxNextWindowRules

/// The matches of one Find in Directory search as a palette page: one row
/// per matching line, filtered by the palette's matcher on the line, the
/// file path and the line number. A row opens its file in cmux at the matching line and column
/// (the Find section's open, ``FindSectionModel/open(_:effects:)``), else in its default app.
@MainActor
public struct FindInDirectoryPage {
    public init() {}
    /// What Insert Path sends text to: the terminal the search ran from.
    public typealias Insert = @MainActor (String) -> Void

    public static func page(query: String, root: String, rg: URL, effects: any FileExplorerEffects,
                     insert: @escaping Insert) -> PalettePageSpec {
        let provider = AsyncPaletteProvider(id: "findInDirectory.results") {
            items(for: await RipgrepSearch.run(rg, query: query, root: root), effects: effects, insert: insert)
        }
        return PalettePageSpec(id: "findInDirectory.results", title: query,
                               placeholder: (root as NSString).abbreviatingWithTildeInPath,
                               symbol: "doc.text.magnifyingglass", providers: [provider])
    }

    package static func items(for outcome: RipgrepSearch.Outcome, effects: any FileExplorerEffects,
                      insert: @escaping Insert) -> [PaletteItem] {
        switch outcome {
        case .failed(let status):
            return [notice(FindInDirectoryStrings.ripgrepExited(status))]
        case .matches(let matches, let limited):
            let rows = matches.map { item(for: $0, effects: effects, insert: insert) }
            return limited ? rows + [notice(FindInDirectoryStrings.limited(RipgrepSearch.limit))] : rows
        }
    }

    private static func notice(_ text: String) -> PaletteItem {
        PaletteItem(id: "findInDirectory.notice", title: text, symbol: "info.circle", isEnabled: false, primary:
            PaletteCommand(id: "none", title: text, effect: .performKeepingOpen {}), rankBias: -1_000)
    }

    private static func item(for match: RipgrepMatch, effects: any FileExplorerEffects, insert: @escaping Insert) -> PaletteItem {
        let url = URL(fileURLWithPath: match.path)
        let location = "\(match.relativePath):\(match.line)"
        let secondary = [
            PaletteCommand(id: "openInDefaultApp", title: FindInDirectoryStrings.open, symbol: "arrow.up.forward.app",
                           effect: .perform { effects.openInDefaultApp(url) }),
            PaletteCommand(id: "reveal", title: FindInDirectoryStrings.revealInFinder, symbol: "folder",
                           effect: .perform { NSWorkspace.shared.revealInBackground([url]) }),
            PaletteCommand(id: "copyPath", title: FindInDirectoryStrings.copyPath, symbol: "doc.on.doc",
                           effect: .perform { copy(match.path) }),
            PaletteCommand(id: "copyRelativePath", title: FindInDirectoryStrings.copyRelativePath, symbol: "doc.on.doc",
                           effect: .perform { copy(match.relativePath) }),
            PaletteCommand(id: "insertPath", title: FindInDirectoryStrings.insertPath, symbol: "text.insert",
                           effect: .perform { if let quoted = WindowRules().shellQuoted(match.path) { insert(quoted) } }),
        ]
        return PaletteItem(
            id: "\(match.path):\(match.line):\(match.column)", title: match.preview, subtitle: location,
            symbol: "doc.text", keywords: [location],
            primary: PaletteCommand(id: "open", title: FindInDirectoryStrings.openInCmux, symbol: "return",
                                    effect: .perform { FindSectionModel.open(match, effects: effects) }),
            secondary: secondary)
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

public struct FindInDirectoryStrings {
    public init() {}
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "FindInDirectory", bundle: .module.inAppLanguage)
    }

    public static var open: String { text("findInDirectory.open", "Open in Default Editor") }
    public static var openInCmux: String { text("findInDirectory.openInCmux", "Open in cmux") }
    public static var revealInFinder: String { text("findInDirectory.revealInFinder", "Reveal in Finder") }
    public static var copyPath: String { text("findInDirectory.copyPath", "Copy Path") }
    public static var copyRelativePath: String { text("findInDirectory.copyRelativePath", "Copy Relative Path") }
    public static var insertPath: String { text("findInDirectory.insertPath", "Insert Path") }
    public static var localOnly: String { text("findInDirectory.localOnly", "Local folders only") }
    public static var ripgrepMissing: String { text("findInDirectory.ripgrepMissing", "ripgrep (rg) is not installed or is not on PATH.") }
    public static func ripgrepExited(_ status: Int32) -> String {
        String(format: text("findInDirectory.ripgrepExited", "rg exited with status %lld"), Int(status))
    }
    public static func limited(_ count: Int) -> String {
        String(format: text("findInDirectory.limited", "First %lld matches"), count)
    }
}
