@testable import CmuxNextFilePages
import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Observation
import os
import Testing

/// Lawrence 2026-12-05 ("we need better title for the tabs, for markdown viewer stuff"): five
/// Markdown tabs in one pane all read "Markdown", the viewer's kind, so none could be told apart.
/// A tab that shows a file or folder is named for what it shows, in every place that names tabs
/// (they all read ``InternalPageTabStore/storeTabItem(_:page:)`` through ``TabTitleResolver``).
@MainActor @Suite(.serialized)
struct DocumentTabTitleTests {
    private struct Fixture {
        let services: AppServices
        let store: DaemonStore
        let tabs: [TabModel]
        func title(_ index: Int) -> String? { services.pages.storeTabItem(tabs[index])?.title }
    }

    /// Restored page tabs (a relaunch): one pane holding a tab per `(page, route)`, none shown yet.
    private static func restored(_ routes: [(page: InternalPageID, route: String)]) throws -> Fixture {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        for provider: any InternalPageProvider in [services.viewers.markdownPages, services.viewers.editorPages,
                                                   services.viewers.fileTrees, services.viewers.filesPanes, services.viewers.diffPages] {
            services.pages.register(provider)
        }
        let store = DaemonStore()
        let snapshots = routes.enumerated().map { index, entry in
            var tab = TabSnapshot(surface: SurfaceID(rawValue: UInt64(index + 1)), kind: .conversation, title: "about:blank")
            tab.conversation = ConversationTabRef(page: entry.page.rawValue, route: entry.route)
            return tab
        }
        let pane = PaneSnapshot(id: 1, tabs: snapshots)
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        services.pages.place = { [store] _ in (store, true) } // the fixture's tree is this Mac's
        let tabs = try routes.indices.map { try #require(store.tab(surface: SurfaceID(rawValue: UInt64($0 + 1)))) }
        return Fixture(services: services, store: store, tabs: tabs)
    }

    private static func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "cn-doc-titles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private static func until(_ reached: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline, !reached() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(reached())
    }

    /// The screenshot's case: a restored Markdown tab is named for its file, never "Markdown".
    @Test func aRestoredMarkdownTabIsNamedForItsFileNotMarkdown() throws {
        let root = try Self.folder()
        let file = root.appending(path: "my-chief-vs-default.md")
        try Self.write("Some notes without a heading.\n", to: file)
        let fixture = try Self.restored([(.markdown, file.path)])
        let title = try #require(fixture.title(0))
        #expect(title != FilePageStrings().markdownTitle)
        #expect(title == "my-chief-vs-default.md")
        #expect(TabTitleResolver(services: fixture.services).title(fixture.tabs[0]) == title)
    }

    /// A Markdown file is named like a web page: by its own title (its leading H1) once read.
    @Test func aMarkdownTabWithAHeadingIsNamedForTheHeading() async throws {
        let root = try Self.folder()
        let file = root.appending(path: "my-chief-vs-default.md")
        try Self.write("# Your Chief vs the default Chief: behavior differences\n\nDate: 2026-12-03.\n", to: file)
        let fixture = try Self.restored([(.markdown, file.path)])
        try await Self.until { fixture.title(0) == "Your Chief vs the default Chief: behavior differences" }
    }

    /// Two README.md tabs from different folders say which folder each one is.
    @Test func sameNamedFilesInDifferentFoldersShowTheirFolder() throws {
        let root = try Self.folder()
        let docs = root.appending(path: "docs/README.md"), app = root.appending(path: "app/README.md")
        try Self.write("plain\n", to: docs)
        try Self.write("plain\n", to: app)
        let fixture = try Self.restored([(.markdown, docs.path), (.markdown, app.path)])
        #expect(fixture.title(0) == "README.md — docs")
        #expect(fixture.title(1) == "README.md — app")
    }

    /// The selected tab of the screenshot had shown its file and still read "Markdown": the strip
    /// named it before its first show and nothing named it again once its page knew the file.
    @Test func aRestoredTabKeepsItsNameWhenItFirstShows() throws {
        let root = try Self.folder()
        let file = root.appending(path: "notes.md")
        try Self.write("plain\n", to: file)
        let fixture = try Self.restored([(.markdown, file.path)])
        let changed = OSAllocatedUnfairLock(initialState: false)
        let before = withObservationTracking { fixture.title(0) } onChange: { changed.withLock { $0 = true } }
        #expect(before == "notes.md")
        _ = fixture.services.pages.view(forStoreTab: fixture.tabs[0], in: fixture.store, local: true, window: nil)
        #expect(fixture.services.pages.storeKey(of: fixture.tabs[0].id) != nil)
        #expect(changed.withLock { $0 }, "the strip reads the tab's name again once it shows")
        #expect(fixture.title(0) == "notes.md")
    }

    /// A shown tab follows its file's title as the page loads, sees on disk, saves or edits it,
    /// as a browser tab follows `document.title`; its hover card names the full path.
    @Test func aShownMarkdownTabRenamesWhenItsHeadingChanges() async throws {
        let root = try Self.folder()
        let file = root.appending(path: "plan.md")
        try Self.write("# First plan\n", to: file)
        let fixture = try Self.restored([(.markdown, file.path)])
        _ = fixture.services.pages.view(forStoreTab: fixture.tabs[0], in: fixture.store, local: true, window: nil)
        let key = try #require(fixture.services.pages.storeKey(of: fixture.tabs[0].id))
        try await Self.until { fixture.title(0) == "First plan" }
        #expect(fixture.services.pages.documentPath(of: fixture.tabs[0]) == file.path)
        let changed = OSAllocatedUnfairLock(initialState: false)
        _ = withObservationTracking { fixture.title(0) } onChange: { changed.withLock { $0 = true } }
        FilePageTabHost(service: fixture.services.viewers.markdownPages, key: key).read("# Second plan\n\nmore\n", of: file)
        #expect(changed.withLock { $0 }, "the strip hears the new heading")
        #expect(fixture.title(0) == "Second plan")
        FilePageTabHost(service: fixture.services.viewers.markdownPages, key: key).read("No heading any more\n", of: file)
        #expect(fixture.title(0) == "plan.md")
    }

    /// The title is the document's own: front matter first, then a leading H1; a document whose
    /// first heading is lower, or whose `#` lines are code, is named for its file.
    @Test func aMarkdownTitleIsTheDocumentsOwn() async throws {
        let root = try Self.folder()
        let cases: [(name: String, text: String, title: String)] = [
            ("front.md", "---\ntitle: \"Release notes\"\n---\n# Other\n", "Release notes"),
            ("closing.md", "<!-- generated -->\n\n#   **Fleet** [status](https://x)  ##\n", "Fleet status"),
            ("setext.md", "Setext title\n============\n", "Setext title"),
            ("section.md", "## Only a section\n# Later\n", "section.md"),
            ("fenced.md", "```sh\n# a comment\n```\nplain\n", "fenced.md"),
        ]
        for entry in cases { try Self.write(entry.text, to: root.appending(path: entry.name)) }
        let fixture = try Self.restored(cases.map { (.markdown, root.appending(path: $0.name).path) })
        for (index, entry) in cases.enumerated() {
            try await Self.until { fixture.title(index) == entry.title }
        }
    }

    /// Another machine's Markdown tab is named for its route's file, before and after it shows (this Mac
    /// shows no file for it), and never for a file at the same path on this Mac's disk.
    @Test func aRemoteMarkdownTabKeepsItsFileNameAndNeverReadsThisMac() async throws {
        let root = try Self.folder()
        let file = root.appending(path: "remote-notes.md")
        try Self.write("# This Mac's heading\n", to: file)
        let fixture = try Self.restored([(.markdown, file.path)])
        fixture.services.pages.place = { [store = fixture.store] _ in (store, false) }
        #expect(fixture.title(0) == "remote-notes.md")
        _ = fixture.services.pages.view(forStoreTab: fixture.tabs[0], in: fixture.store, local: false, window: nil)
        #expect(fixture.services.pages.storeKey(of: fixture.tabs[0].id) != nil)
        #expect(fixture.title(0) == "remote-notes.md", "a shown remote tab still reads as its file, not \"Markdown\"")
        for _ in 0..<200 { await Task.yield() }
        #expect(fixture.title(0) == "remote-notes.md", "no heading read from this Mac")
    }

    /// The guard: no viewer that shows a file or folder falls back to its kind's name.
    @Test func noFileOrFolderViewerIsNamedForItsKind() throws {
        let root = try Self.folder()
        let swift = root.appending(path: "Sources/App.swift"), project = root.appending(path: "project")
        try Self.write("let x = 1\n", to: swift)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let cases: [(page: InternalPageID, route: String, title: String)] = [
            (.editor, swift.path, "App.swift"), (.files, project.path, "project"),
            (.filesPane, project.path, "project"), (.diff, project.path, "project"),
        ]
        let fixture = try Self.restored(cases.map { ($0.page, $0.route) })
        for (index, entry) in cases.enumerated() {
            let kind = try #require(fixture.services.pages.provider(entry.page)).title
            #expect(fixture.title(index) != kind, "a \(entry.page.rawValue) tab reads as its kind")
            #expect(fixture.title(index) == entry.title, "a \(entry.page.rawValue) tab")
        }
    }
}
