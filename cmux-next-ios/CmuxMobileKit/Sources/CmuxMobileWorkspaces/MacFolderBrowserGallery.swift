#if DEBUG && os(iOS)
import CmuxMobileModel
import SwiftUI

/// The folder browser (``MacFolderBrowser``) on a fixed Mac file system, for screenshots and UI
/// tests of every state. Scenarios: `home` (opens at the home folder), `root` (opens at `/`),
/// `hidden` (home with hidden files on), `big` (a folder of 1,200 projects, paged 200 at a time),
/// `empty` (a folder with only hidden files), `fail` (the Mac refuses the folder).
/// New Chat Here starts nothing: the gallery says where it would (`folders.started`).
public struct MacFolderBrowserGallery: View {
    @State private var model: MacFolderBrowserModel
    @State private var backend: GalleryFolderBackend
    @State private var started: String?
    private let scenario: String

    public init(scenario: String) {
        let backend = GalleryFolderBackend(scenario: scenario)
        _backend = State(initialValue: backend)
        _model = State(initialValue: MacFolderBrowserModel(macID: "gallery", backend: backend))
        self.scenario = scenario
    }

    public var body: some View {
        NavigationStack {
            MacFolderBrowser(model: model, macName: "Studio Mac", catalog: { try await backend.agentCatalog(on: "gallery") }) { folder, start in
                started = "\(start.harness ?? "default") in \(folder)"
                return nil
            }
        }
        .overlay(alignment: .top) {
            if let started {
                Text(started)
                    .font(.footnote)
                    .padding(8)
                    .background(.thinMaterial, in: .capsule)
                    .accessibilityIdentifier("folders.started")
            }
        }
        .task {
            if model.page == nil {
                switch scenario {
                case "root": await model.open("/")
                case "hidden": await model.setShowsHidden(true)
                case "big": await model.open(GalleryFolderBackend.home + "/Development")
                case "empty": await model.open(GalleryFolderBackend.home + "/.only-hidden")
                default: await model.open(nil)
                }
            }
        }
    }
}

/// A Mac's folders in memory, listed as acpmux lists them: folders first, then files, by name,
/// hidden entries only when asked, a page of `pageSize` at a time.
@MainActor
final class GalleryFolderBackend: MacFolderBrowsing {
    static let home = "/Users/aziz"
    let scenario: String
    let pageSize = 200
    /// How many pages were read (UI tests check paging through the HUD-less list).
    private(set) var reads = 0

    init(scenario: String) { self.scenario = scenario }

    struct Refused: LocalizedError {
        var errorDescription: String? { "The gallery's Mac doesn't let this iPhone read that folder." }
    }

    func canBrowseFolders(on macID: String) -> Bool { true }

    /// Each folder's entries: (name, is a folder).
    static func children(_ path: String) -> [(String, Bool)] {
        switch path {
        case "/":
            return [("Applications", true), ("Library", true), ("System", true), ("Users", true), ("Volumes", true),
                    ("opt", true), ("private", true), ("usr", true), (".file", false), (".vol", true)]
        case "/Users": return [("aziz", true), ("Shared", true), (".localized", false)]
        case home:
            return [("Desktop", true), ("Development", true), ("Documents", true), ("Downloads", true), ("Movies", true),
                    ("Music", true), ("Pictures", true), (".claude", true), (".codex", true), (".config", true), (".ssh", true),
                    (".zshrc", false), (".gitconfig", false), ("notes.md", false), ("todo.txt", false)]
        case home + "/Development":
            let projects = (0..<1_200).map { (String(format: "project-%04d", $0), true) }
            return [("cmux", true), ("cmuxterm-hq", true), ("ghostty", true)] + projects + [(".DS_Store", false)]
        case home + "/.only-hidden": return [(".env", false), (".cache", true)]
        default: return [("src", true), ("tests", true), ("README.md", false), ("Package.swift", false), (".git", true)]
        }
    }

    func folderPage(_ path: String?, hidden: Bool, cursor: String?, on macID: String) async throws -> MacFolderPage {
        // motion: not an animation; the gallery's Mac answers after a network-like delay.
        try await Task.sleep(for: .milliseconds(250))
        reads += 1
        if scenario == "fail" { throw Refused() }
        let path = path ?? Self.home
        let entries = Self.children(path)
            .filter { hidden || !$0.0.hasPrefix(".") }
            .sorted { ($0.1 ? 0 : 1, $0.0.lowercased()) < ($1.1 ? 0 : 1, $1.0.lowercased()) }
            .map { name, folder in
                MacFolderEntry(path: (path == "/" ? "" : path) + "/" + name, name: name, kind: folder ? .folder : .file,
                               hidden: name.hasPrefix("."))
            }
        let start = cursor.flatMap(Int.init) ?? 0
        let end = min(entries.count, start + pageSize)
        let parent = path == "/" ? nil : ((path as NSString).deletingLastPathComponent)
        return MacFolderPage(path: path, parent: parent, home: Self.home, entries: Array(entries[min(start, end)..<end]),
                             nextCursor: end < entries.count ? String(end) : nil, total: entries.count)
    }

    func agentCatalog(on macID: String) async throws -> AgentCatalog {
        AgentCatalog(harnesses: [
            AgentHarnessChoice(id: "claude", name: "Claude Code", family: "claude", isDefault: true,
                               models: [AgentModelChoice(id: "opus", name: "Opus"), AgentModelChoice(id: "sonnet", name: "Sonnet")]),
            AgentHarnessChoice(id: "codex", name: "Codex", family: "codex"),
            AgentHarnessChoice(id: "gemini", name: "Gemini CLI", family: "gemini"),
            AgentHarnessChoice(id: "opencode", name: "OpenCode", family: "opencode"),
        ])
    }

    func startChat(inFolder folder: String, start: AgentChatStart, on macID: String) async throws -> Workspace {
        throw Refused()
    }
}
#endif
