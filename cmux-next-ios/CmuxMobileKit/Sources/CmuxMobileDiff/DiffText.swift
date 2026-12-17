import Foundation

/// The diff viewer's words, from this module's catalog. The module had none, so its titles, buttons,
/// toggles and VoiceOver labels resolved in the app's bundle, which has no catalog either: "3 files
/// changed", "Mark Viewed", "Wrap Lines" and "Next file" read English on every phone.
enum DiffText {
    static var catalogBundle: Bundle { .module }

    static func filesChanged(_ count: Int) -> String {
        String(localized: "mobile.diff.filesChanged", defaultValue: "\(count) files changed", bundle: .module)
    }
    static func viewedOf(_ viewed: Int, _ total: Int) -> String {
        String(localized: "mobile.diff.viewedOf", defaultValue: "\(viewed) of \(total) viewed", bundle: .module)
    }
    static func matchOf(_ index: Int, _ total: Int) -> String {
        String(localized: "mobile.diff.matchOf", defaultValue: "\(index) of \(total)", bundle: .module)
    }
    static func expandLines(_ count: Int) -> String {
        String(localized: "mobile.diff.expandLines", defaultValue: "Expand \(count) lines", bundle: .module)
    }
    static func expandHiddenLines(_ count: Int) -> String {
        String(localized: "mobile.diff.expandHiddenLines", defaultValue: "Expand \(count) hidden lines", bundle: .module)
    }
    static func addedLine(_ at: String, _ text: String) -> String {
        String(localized: "mobile.diff.line.added", defaultValue: "added line\(at): \(text)", bundle: .module)
    }
    static func removedLine(_ at: String, _ text: String) -> String {
        String(localized: "mobile.diff.line.removed", defaultValue: "removed line\(at): \(text)", bundle: .module)
    }
    static func contextLine(_ at: String, _ text: String) -> String {
        String(localized: "mobile.diff.line.context", defaultValue: "line\(at): \(text)", bundle: .module)
    }

    /// The title bar's second line: "Turn 3 · 4 files".
    static func subtitleFiles(_ subtitle: String, _ count: Int) -> String {
        let files = String(localized: "mobile.diff.fileCount", defaultValue: "\(count) files", bundle: .module)
        return String(localized: "mobile.diff.subtitleFiles", defaultValue: "\(subtitle) · \(files)", bundle: .module)
    }
    /// VoiceOver for `+12 −4`.
    static func counts(additions: Int, deletions: Int) -> String {
        let added = String(localized: "mobile.diff.additions", defaultValue: "\(additions) additions", bundle: .module)
        let removed = String(localized: "mobile.diff.deletions", defaultValue: "\(deletions) deletions", bundle: .module)
        return String(localized: "mobile.diff.counts", defaultValue: "\(added), \(removed)", bundle: .module)
    }
    static var copyLine: String { String(localized: "mobile.diff.copyLine", defaultValue: "Copy Line", bundle: .module) }
    static var copyWithLineNumber: String {
        String(localized: "mobile.diff.copyWithLineNumber", defaultValue: "Copy with Line Number", bundle: .module)
    }

    static var modified: String { String(localized: "mobile.diff.status.modified", defaultValue: "Modified", bundle: .module) }
    static var added: String { String(localized: "mobile.diff.status.added", defaultValue: "Added", bundle: .module) }
    static var deleted: String { String(localized: "mobile.diff.status.deleted", defaultValue: "Deleted", bundle: .module) }
    static var renamed: String { String(localized: "mobile.diff.status.renamed", defaultValue: "Renamed", bundle: .module) }

    static var viewed: String { String(localized: "mobile.diff.viewed", defaultValue: "Viewed", bundle: .module) }
    static var markViewed: String { String(localized: "mobile.diff.markViewed", defaultValue: "Mark Viewed", bundle: .module) }
    static var markAsViewed: String { String(localized: "mobile.diff.markAsViewed", defaultValue: "Mark as viewed", bundle: .module) }
    static var viewedNote: String {
        String(localized: "mobile.diff.viewedNote", defaultValue: "Viewed. Tap Viewed to show the diff again.", bundle: .module)
    }

    static var layout: String { String(localized: "mobile.diff.layout", defaultValue: "Layout", bundle: .module) }
    static var unified: String { String(localized: "mobile.diff.layout.unified", defaultValue: "Unified", bundle: .module) }
    static var split: String { String(localized: "mobile.diff.layout.split", defaultValue: "Split", bundle: .module) }
    static var wrapLines: String { String(localized: "mobile.diff.wrapLines", defaultValue: "Wrap Lines", bundle: .module) }
    static var hideWhitespace: String { String(localized: "mobile.diff.hideWhitespace", defaultValue: "Hide Whitespace", bundle: .module) }
    static var showViewedFiles: String { String(localized: "mobile.diff.showViewedFiles", defaultValue: "Show Viewed Files", bundle: .module) }
    static var options: String { String(localized: "mobile.diff.options", defaultValue: "Diff options", bundle: .module) }

    static var previousFile: String { String(localized: "mobile.diff.previousFile", defaultValue: "Previous file", bundle: .module) }
    static var nextFile: String { String(localized: "mobile.diff.nextFile", defaultValue: "Next file", bundle: .module) }
    static var previousHunk: String { String(localized: "mobile.diff.previousHunk", defaultValue: "Previous Hunk", bundle: .module) }
    static var nextHunk: String { String(localized: "mobile.diff.nextHunk", defaultValue: "Next Hunk", bundle: .module) }
    static var searchInFile: String { String(localized: "mobile.diff.searchInFile", defaultValue: "Search in File", bundle: .module) }
    static var searchField: String { String(localized: "mobile.diff.searchField", defaultValue: "Search in this file", bundle: .module) }
    static var noMatches: String { String(localized: "mobile.diff.noMatches", defaultValue: "No matches", bundle: .module) }
    static var previousMatch: String { String(localized: "mobile.diff.previousMatch", defaultValue: "Previous match", bundle: .module) }
    static var nextMatch: String { String(localized: "mobile.diff.nextMatch", defaultValue: "Next match", bundle: .module) }
    static var done: String { String(localized: "mobile.diff.done", defaultValue: "Done", bundle: .module) }
    static var openFile: String { String(localized: "mobile.diff.openFile", defaultValue: "Open File", bundle: .module) }
    static var copyPath: String { String(localized: "mobile.diff.copyPath", defaultValue: "Copy Path", bundle: .module) }
    static var fileActions: String { String(localized: "mobile.diff.fileActions", defaultValue: "File actions", bundle: .module) }
    static var linesNotShown: String { String(localized: "mobile.diff.linesNotShown", defaultValue: "Lines not shown", bundle: .module) }
}
