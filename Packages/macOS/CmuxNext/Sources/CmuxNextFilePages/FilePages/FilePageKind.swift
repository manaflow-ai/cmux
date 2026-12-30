public import CmuxNextDesign
public import CmuxNextIcons
public import CmuxNextPages
public import Foundation

/// The two file pages. They share one host (``FilePageService``, ``FilePageProvider``): open,
/// watch, save, links and recents; this says where they differ.
public nonisolated enum FilePageKind: String, Sendable, CaseIterable {
    case markdown
    case editor

    @MainActor public var descriptor: PageDescriptor { self == .markdown ? .markdown : .editor }

    /// The page's theme surface (`appearance.surfaces.markdown`, `.editor`).
    public var surface: SurfaceKind { self == .markdown ? .markdown : .editor }

    /// `cmux.markdown`, `cmux.editor`: the op prefix without its dot.
    @MainActor public var namespace: String { descriptor.id }

    @MainActor public func op(_ name: String) -> String { "\(namespace).\(name)" }

    /// The page's settings section (`markdown.*`, `editor.*`) and its `<config dir>/<section>/theme.css`.
    public var section: String { rawValue }

    /// The viewers' recents list this page reads and records into (R89).
    @MainActor public var recents: ViewerRecents.Kind { self == .markdown ? .markdown : .file }

    public var symbol: String { self == .markdown ? "doc.richtext" : "chevron.left.forwardslash.chevron.right" }

    public var icon: IconName { self == .markdown ? .fileText : .code }

    public var title: String { self == .markdown ? FilePageStrings.markdownTitle : FilePageStrings.editorTitle }

    /// Whether this page opens `url`: the markdown page only Markdown files, the editor any file.
    public func accepts(_ url: URL) -> Bool {
        self == .editor || Self.isMarkdown(url)
    }

    public static func isMarkdown(_ url: URL) -> Bool {
        ["md", "markdown"].contains(url.pathExtension.lowercased())
    }
}

/// The file pages' host strings (table `FilePages`). The pages' own labels ship with the pages.
public nonisolated struct FilePageStrings {
    public nonisolated init() {}
    public static var markdownTitle: String {
        String(localized: "filePages.markdown.tabTitle", defaultValue: "Markdown", table: "FilePages", bundle: .module.inAppLanguage)
    }

    public static var editorTitle: String {
        String(localized: "filePages.editor.tabTitle", defaultValue: "Editor", table: "FilePages", bundle: .module.inAppLanguage)
    }

    public static var noFilePage: String {
        String(localized: "filePages.noFilePage", defaultValue: "No file page has the keyboard.", table: "FilePages", bundle: .module.inAppLanguage)
    }

    public static var notAFile: String {
        String(localized: "filePages.notAFile", defaultValue: "That file cannot be opened.", table: "FilePages", bundle: .module.inAppLanguage)
    }

    public static func openOutsideTitle(_ path: String) -> String {
        String(format: String(localized: "filePages.openOutside.title", defaultValue: "Open “%@”?", table: "FilePages", bundle: .module.inAppLanguage), path)
    }

    public static var openOutsideDetail: String {
        String(localized: "filePages.openOutside.detail", defaultValue: "A link in this page points outside the folder of the file you opened.",
               table: "FilePages", bundle: .module.inAppLanguage)
    }

    public static func restoreConflict(_ name: String) -> String {
        String(format: String(localized: "filePages.restoreConflict",
                              defaultValue: "“%@” changed on disk after its recovered draft was saved. The draft is open as unsaved changes; saving replaces the file.",
                              table: "FilePages", bundle: .module.inAppLanguage), name)
    }

    public static func noRecovery(_ name: String) -> String {
        String(format: String(localized: "filePages.noRecovery", defaultValue: "No crash recovery for “%@”: the file is too large.",
                              table: "FilePages", bundle: .module.inAppLanguage), name)
    }

    /// The Copy Settings from VS Code or Zed action found no other editor's settings.
    public static var noEditorSettings: String {
        String(localized: "filePages.editorSettings.none",
               defaultValue: "No VS Code, Cursor, Windsurf, VSCodium or Zed settings were found.", table: "FilePages", bundle: .module.inAppLanguage)
    }

    /// The action copied `count` keys from `from` (a product name) into cmux.json.
    public static func editorSettingsCopied(_ count: Int, from: String) -> String {
        String(format: String(localized: "filePages.editorSettings.copied",
                              defaultValue: "Code editor settings from %1$@ copied into cmux.json: %2$ld.", table: "FilePages", bundle: .module.inAppLanguage),
               from, count)
    }

    public static var noPane: String {
        String(localized: "filePages.noPane", defaultValue: "No pane is open to show the file.", table: "FilePages", bundle: .module.inAppLanguage)
    }

    public static var resetColumnWidths: String {
        String(localized: "filePages.markdown.resetColumnWidths", defaultValue: "Reset Column Widths", table: "FilePages", bundle: .module.inAppLanguage)
    }
}
