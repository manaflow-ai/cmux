import AppKit
import CmuxNextDaemon
import CmuxNextDiff

/// The diff host behind R89's open actions: ``DiffViewerOpening`` is
/// ``DiffPageService/open(folder:source:in:focus:)``, and the empty state's
/// `cmux.diff.chooseFolder` asks with the cmux picker instead of the system
/// panel.
extension DiffPageService: DiffViewerOpening {
    func openDiff(directory: String, turn: DiffTurn?, showTurn: Bool, in pane: PaneController, focus: Bool,
                  onPaneMachine: Bool, created: (@MainActor (SurfaceID) -> Void)?,
                  failed: (@MainActor ((any Error)?) -> Void)?) async throws {
        do {
            try await open(folder: URL(fileURLWithPath: directory, isDirectory: true), source: turn != nil && showTurn ? .turn : .default,
                           turn: turn, in: pane, focus: focus, on: onPaneMachine ? pane.daemon : nil, created: created, failed: failed)
        } catch .unavailable(let reason) {
            throw ActionFailure(message: reason)
        } catch {
            throw ActionFailure(message: DiffPageStrings.notRepository)
        }
    }
}

extension DiffPageService {
    /// The page a file of the diff opens on in a tab (D4): its source in the code editor, at the
    /// line, so a web page (HTML, SVG) never renders and runs a repository's script there; a
    /// Markdown file its page, unless a line was asked for (the page has no lines); images, PDFs
    /// and media the browser tab's preview, which runs nothing.
    enum FilePage: Equatable {
        case editor
        case viewer
    }

    nonisolated static func filePage(for file: URL, line: Int?) -> FilePage {
        switch FilePageOpener.kind(for: file) {
        case .editor?: .editor
        case .markdown?: line == nil ? .viewer : .editor
        case nil: .viewer
        }
    }
}

/// `cmux.diff.chooseFolder` through the cmux picker (folder mode, the diff
/// recents first).
final class PickerDiffFolderChooser: DiffFolderChoosing {
    // crash-allow: ViewerService owns the diff page service that holds this chooser, so it outlives it.
    private unowned let viewers: ViewerService

    init(viewers: ViewerService) {
        self.viewers = viewers
    }

    func chooseFolder(start: URL?, anchor: NSWindow?) async -> URL? {
        await viewers.picker.open(.init(choose: .folders, startDirectory: start, recents: [.diff]), over: anchor)?.first
    }
}
