import Foundation

/// The words a drawn menu's header and search show (``GlassMenuHeaderView``, ``GlassMenu``'s filter).
nonisolated enum GlassMenuStrings {
    static var search: String { String(localized: "glassMenu.search", defaultValue: "Search", bundle: .localizedModule) }
    static var endSearch: String { String(localized: "glassMenu.endSearch", defaultValue: "End Search", bundle: .localizedModule) }
    static var nameOrSearch: String {
        String(localized: "glassMenu.nameOrSearch", defaultValue: "Name or search", bundle: .localizedModule)
    }
    static var rename: String { String(localized: "glassMenu.rename", defaultValue: "Rename", bundle: .localizedModule) }
    static var noResults: String { String(localized: "glassMenu.noResults", defaultValue: "No Results", bundle: .localizedModule) }
    /// The search's first row where the name box also searches: renames the subject to what was typed.
    static func renameTo(_ name: String) -> String {
        String(format: String(localized: "glassMenu.renameTo", defaultValue: "Rename to “%@”", bundle: .localizedModule), name)
    }
}
