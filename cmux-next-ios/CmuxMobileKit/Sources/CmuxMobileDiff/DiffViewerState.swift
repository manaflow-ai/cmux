import CmuxMobileDesign
import Foundation
import Observation

/// Viewer preferences shared by the file list and file screens (SPEC 12.1 `ellipsis` menu).
@MainActor
@Observable
public final class DiffViewerState {
    public enum Layout: String, CaseIterable, Sendable { case unified = "Unified", split = "Split" }

    public var changeSet: DiffChangeSet
    public var layout: Layout = .unified
    /// Starts from Settings → Terminal → Wrap code and diff lines; the
    /// viewer's menu changes it for this screen.
    public var wrapLines = CmuxMobilePreferences.wrapCode()
    public var hideWhitespace = false
    public var showViewed = true
    /// The shared viewed marks (`DiffViewedStore`): the transcript, Changes, Review and
    /// the file screen all read and write the same model.
    public let viewedStore: DiffViewedStore

    public init(changeSet: DiffChangeSet, viewedStore: DiffViewedStore = .shared) {
        self.changeSet = changeSet
        self.viewedStore = viewedStore
    }

    /// Ids of this change set's files that are viewed.
    public var viewed: Set<String> { viewedStore.viewedIDs(in: changeSet) }

    public func isViewed(_ file: DiffFile) -> Bool { viewedStore.isViewed(file) }

    public func toggleViewed(_ file: DiffFile) {
        viewedStore.toggle(file)
    }

    /// What a file screen shows under its sticky header.
    public enum FileBody: Equatable, Sendable { case code, collapsed, preparing }

    /// A viewed file collapses to its header, as the Mac's diff viewer collapses a file marked
    /// viewed (`toggleViewedItem`): no code and no words. The header's check, the screen's only
    /// Viewed control, opens it again.
    public nonisolated static func fileBody(isViewed: Bool, isPrepared: Bool) -> FileBody {
        isViewed ? .collapsed : (isPrepared ? .code : .preparing)
    }
}

extension DiffChangeSet {
    /// The Changes list's first row: "3 files changed". The count is said there only.
    public var filesChangedTitle: String {
        "\(files.count) \(files.count == 1 ? "file" : "files") changed"
    }

    /// The nav bar's second line: where the changes come from ("Edits in this chat"), without
    /// the file count the first row already says; nil when the source has no name.
    public var sourceLine: String? {
        subtitle.isEmpty ? nil : subtitle
    }
}
