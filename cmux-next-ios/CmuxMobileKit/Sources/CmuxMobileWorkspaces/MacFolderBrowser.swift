#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import Observation
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// The folder browser's strings (this module's catalog, nine locales).
enum FolderText {
    static var title: String { String(localized: "mobile.folders.title", defaultValue: "Folders", bundle: .module) }
    static var home: String { String(localized: "mobile.folders.home", defaultValue: "Home", bundle: .module) }
    static var root: String { String(localized: "mobile.folders.root", defaultValue: "Computer Root", bundle: .module) }
    static var up: String { String(localized: "mobile.folders.up", defaultValue: "Enclosing Folder", bundle: .module) }
    static var showHidden: String { String(localized: "mobile.folders.showHidden", defaultValue: "Show Hidden Files", bundle: .module) }
    static var newChatHere: String { String(localized: "mobile.folders.newChatHere", defaultValue: "New Chat Here", bundle: .module) }
    static var otherFolder: String { String(localized: "mobile.folders.otherFolder", defaultValue: "Other Folder…", bundle: .module) }
    static var newChatInFolder: String {
        String(localized: "mobile.folders.newChatInFolder", defaultValue: "New Chat in Folder…", bundle: .module)
    }
    static var loading: String { String(localized: "mobile.folders.loading", defaultValue: "Loading folder…", bundle: .module) }
    static var loadFailed: String { String(localized: "mobile.folders.loadFailed", defaultValue: "Couldn't open this folder", bundle: .module) }
    static var tryAgain: String { String(localized: "mobile.folders.tryAgain", defaultValue: "Try Again", bundle: .module) }
    static var empty: String { String(localized: "mobile.folders.empty", defaultValue: "Empty Folder", bundle: .module) }
    static var emptyHidden: String {
        String(localized: "mobile.folders.emptyHidden", defaultValue: "Only hidden files are here. Show Hidden Files to see them.", bundle: .module)
    }
    static var cancel: String { String(localized: "mobile.folders.cancel", defaultValue: "Cancel", bundle: .module) }
    static var starting: String { String(localized: "mobile.folders.starting", defaultValue: "Starting chat…", bundle: .module) }
    static var couldntStart: String { String(localized: "mobile.folders.couldntStart", defaultValue: "Couldn't start the chat", bundle: .module) }
    static var ok: String { String(localized: "mobile.folders.ok", defaultValue: "OK", bundle: .module) }
    static var notConnected: String {
        String(localized: "mobile.folders.notConnected", defaultValue: "Connect to your Mac first.", bundle: .module)
    }
}

/// One Mac folder at a time, as the Mac's folder picker reads it: acpmux lists and sorts the
/// folder and pages it; this model holds the pages read of the folder on screen, and a bounded
/// cache of the folders read lately (``MacFolderCache``) that a memory warning drops.
@MainActor
@Observable
public final class MacFolderBrowserModel {
    public enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    public private(set) var phase: Phase = .loading
    /// The folder on screen (nil before the first read: the Mac's home).
    public private(set) var page: MacFolderPage?
    public private(set) var loadingMore = false
    public private(set) var moreFailure: String?
    /// Hidden entries listed too (the Mac's ⇧⌘. in a file dialog).
    public private(set) var showsHidden = false

    @ObservationIgnored let macID: String
    @ObservationIgnored private weak var backend: (any MacFolderBrowsing)?
    @ObservationIgnored private(set) var cache: MacFolderCache
    /// Moves on each folder change: a page that lands for a folder left is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var memoryWarnings: (any NSObjectProtocol)?

    public init(macID: String, backend: (any MacFolderBrowsing)?, cache: MacFolderCache = MacFolderCache()) {
        self.macID = macID
        self.backend = backend
        self.cache = cache
    }

    /// Drops the cache on a memory warning while the browser is up.
    func watchMemory() {
        guard memoryWarnings == nil else { return }
        memoryWarnings = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.purge() }
        }
    }

    func stopWatchingMemory() {
        if let memoryWarnings { NotificationCenter.default.removeObserver(memoryWarnings) }
        memoryWarnings = nil
    }

    /// The cached folders go (the one on screen stays drawn).
    public func purge() {
        cache.purge()
    }

    /// The folder on screen's path.
    public var path: String? { page?.path }

    /// Opens `path` (nil: the Mac's home): from the cache at once when read lately, then read again.
    public func open(_ path: String?) async {
        generation &+= 1
        let generation = generation
        moreFailure = nil
        loadingMore = false
        if let path, let kept = cache.page(.init(path: path, hidden: showsHidden)) {
            page = kept
            phase = .loaded
        } else {
            phase = .loading
        }
        guard let backend else {
            phase = .failed(FolderText.notConnected)
            return
        }
        do {
            let read = try await backend.folderPage(path, hidden: showsHidden, cursor: nil, on: macID)
            guard generation == self.generation else { return }
            // A folder read lately keeps its later pages only when its first page is the same.
            if let kept = page, kept.path == read.path, kept.entries.starts(with: read.entries), kept.entries.count > read.entries.count {
                page = kept
            } else {
                page = read
            }
            phase = .loaded
            remember()
        } catch is CancellationError {
        } catch {
            guard generation == self.generation else { return }
            if page?.path == path, page != nil { moreFailure = UserFacingError.message(error) } else { phase = .failed(UserFacingError.message(error)) }
        }
    }

    /// The next page of the folder on screen.
    public func loadMore() async {
        guard let backend, let current = page, let cursor = current.nextCursor, !loadingMore else { return }
        loadingMore = true
        moreFailure = nil
        defer { loadingMore = false }
        let generation = generation
        do {
            let next = try await backend.folderPage(current.path, hidden: showsHidden, cursor: cursor, on: macID)
            guard generation == self.generation, var now = page, now.path == current.path else { return }
            let known = Set(now.entries.map(\.path))
            now.entries += next.entries.filter { !known.contains($0.path) }
            now.nextCursor = next.nextCursor
            now.total = next.total ?? now.total
            page = now
            remember()
        } catch {
            guard generation == self.generation else { return }
            moreFailure = UserFacingError.message(error)
        }
    }

    public func setShowsHidden(_ on: Bool) async {
        guard on != showsHidden else { return }
        showsHidden = on
        await open(page?.path)
    }

    private func remember() {
        guard let page else { return }
        cache.keep(page, for: .init(path: page.path, hidden: showsHidden))
    }

    /// The paged list's edge for the folder on screen.
    public var edge: PagedListEdge {
        if loadingMore { return .loading }
        if let moreFailure { return .failed(moreFailure) }
        return page?.nextCursor == nil ? .end : .more
    }

    /// The rows: the entries the Mac listed (it already left out hidden ones unless asked).
    public var rows: [MacFolderEntry] { page?.entries ?? [] }
}

/// The Mac's folders on a phone: breadcrumbs from `/`, the folder's entries a page at a time,
/// Home, Computer Root, Enclosing Folder and Show Hidden Files, and New Chat Here with the agent
/// picker (every agent the Mac has, and its models). Folders open in place; files show, dimmed.
struct MacFolderBrowser: View {
    let model: MacFolderBrowserModel
    let macName: String
    /// The Mac's agents for the picker.
    let catalog: @MainActor () async throws -> AgentCatalog
    /// Starts the chat in a folder; returns a refusal to show, nil once it opened.
    let start: @MainActor (String, AgentChatStart) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var choosingAgent = false
    @State private var starting = false
    @State private var refusal: String?

    var body: some View {
        VStack(spacing: 0) {
            if let path = model.path { crumbs(path) }
            content
        }
        .background(theme.colors.bg.color.ignoresSafeArea())
        .navigationTitle(model.path.map(Self.title) ?? FolderText.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(FolderText.cancel) { dismiss() }
                    .accessibilityIdentifier("folders.cancel")
            }
            ToolbarItem(placement: .topBarTrailing) { placesMenu }
            ToolbarItem(placement: .bottomBar) {
                Button {
                    choosingAgent = true
                } label: {
                    if starting {
                        // placeholder-ok: the person tapped New Chat Here; the button shows the start runs.
                        CmuxSpinner(label: Text(FolderText.starting))
                    } else {
                        Label(FolderText.newChatHere, systemImage: "bubble.left.and.bubble.right")
                            .labelStyle(.titleAndIcon)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.path == nil || starting)
                .accessibilityIdentifier("folders.newChatHere")
            }
        }
        .toolbar(.visible, for: .bottomBar)
        .task {
            model.watchMemory()
            if model.page == nil { await model.open(nil) }
        }
        .onDisappear { model.stopWatchingMemory() }
        .sheet(isPresented: $choosingAgent) {
            AgentChooser(load: catalog) { chosen in
                guard let folder = model.path else { return }
                starting = true
                Task {
                    let refused = await start(folder, chosen)
                    starting = false
                    if let refused { refusal = refused } else { dismiss() }
                }
            }
        }
        .alert(FolderText.couldntStart, isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) {
            Button(FolderText.ok, role: .cancel) {}
        } message: {
            Text(refusal ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            CmuxSpinner(label: Text(FolderText.loading))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("folders.loading")
        case .failed(let message):
            ContentUnavailableView {
                Label(FolderText.loadFailed, systemImage: "folder.badge.questionmark")
            } description: {
                Text(message)
            } actions: {
                RetryButton(FolderText.tryAgain) { Task { await model.open(model.path) } }
            }
            .accessibilityIdentifier("folders.failed")
        case .loaded:
            PagedList(direction: .down, items: model.rows, phase: .loaded, edge: model.edge,
                      loadMore: { Task { await model.loadMore() } },
                      retry: { await model.loadMore() }) { entry in
                row(entry)
            } empty: {
                ContentUnavailableView(FolderText.empty, systemImage: "folder",
                                       description: model.showsHidden ? nil : Text(FolderText.emptyHidden))
            }
            .pagedRefresh { await model.open(model.path) }
            .pagedIdentifier("folders.list")
        }
    }

    private var placesMenu: some View {
        Menu {
            Button(FolderText.home, systemImage: "house") { Task { await model.open(model.page?.home.nilIfEmpty) } }
                .accessibilityIdentifier("folders.home")
            Button(FolderText.root, systemImage: "desktopcomputer") { Task { await model.open("/") } }
                .accessibilityIdentifier("folders.root")
            if let parent = model.page?.parent {
                Button(FolderText.up, systemImage: "arrow.up.doc") { Task { await model.open(parent) } }
                    .accessibilityIdentifier("folders.up")
            }
            Divider()
            Toggle(FolderText.showHidden, systemImage: "eye", isOn: Binding(
                get: { model.showsHidden }, set: { on in Task { await model.setShowsHidden(on) } }))
                .accessibilityIdentifier("folders.hidden")
        } label: {
            Label(FolderText.title, systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("folders.places")
    }

    /// `/ › Users › aziz › code`: each crumb opens its folder; the last is where the list is.
    private func crumbs(_ path: String) -> some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    let crumbs = MacFolderPage.crumbs(path)
                    ForEach(Array(crumbs.enumerated()), id: \.element.path) { index, crumb in
                        if index > 0 {
                            Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(theme.colors.label2.color)
                                .accessibilityHidden(true)
                        }
                        Button(crumb.name == "/" ? macName : crumb.name) { Task { await model.open(crumb.path) } }
                            .font(.footnote.weight(index == crumbs.count - 1 ? .semibold : .regular))
                            .foregroundStyle(index == crumbs.count - 1 ? theme.colors.label.color : theme.colors.label2.color)
                            .disabled(index == crumbs.count - 1)
                            .id(crumb.path)
                            .accessibilityIdentifier("folders.crumb.\(crumb.path)")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .onAppear { reader.scrollTo(path, anchor: .trailing) }
            .onChange(of: path) { reader.scrollTo(path, anchor: .trailing) }
        }
    }

    private func row(_ entry: MacFolderEntry) -> some View {
        Button {
            guard entry.opens else { return }
            Task { await model.open(entry.path) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: Self.icon(entry))
                    .foregroundStyle(entry.opens ? Color.accentColor : theme.colors.label2.color)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                Text(entry.name)
                    .foregroundStyle(entry.opens ? theme.colors.label.color : theme.colors.label2.color)
                    .opacity(entry.hidden ? 0.6 : 1)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if entry.opens {
                    Image(systemName: "chevron.forward").font(.footnote).foregroundStyle(theme.colors.label2.color)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(.rect)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / 3).padding(.leading, 56)
            }
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(!entry.opens)
        .accessibilityIdentifier("folders.row.\(entry.name)")
    }

    static func icon(_ entry: MacFolderEntry) -> String {
        switch entry.kind {
        case .folder: "folder.fill"
        case .link: "folder.badge.gearshape"
        case .file: "doc"
        }
    }

    /// The folder's own name for the title (`/` is the Mac's root).
    static func title(_ path: String) -> String {
        path == "/" ? FolderText.root : (path as NSString).lastPathComponent
    }
}

/// The folder browser in its own navigation stack, presented as a sheet.
struct MacFolderBrowserSheet: View {
    @State private var model: MacFolderBrowserModel
    let macName: String
    let catalog: @MainActor () async throws -> AgentCatalog
    let start: @MainActor (String, AgentChatStart) async -> String?

    init(macID: String, macName: String, browsing: any MacFolderBrowsing,
         start: @escaping @MainActor (String, AgentChatStart) async -> String?) {
        _model = State(initialValue: MacFolderBrowserModel(macID: macID, backend: browsing))
        self.macName = macName
        catalog = { [weak browsing] in
            guard let browsing else { throw WorkspaceCreationError(FolderText.notConnected, isForPerson: true) }
            return try await browsing.agentCatalog(on: macID)
        }
        self.start = start
    }

    var body: some View {
        NavigationStack {
            MacFolderBrowser(model: model, macName: macName, catalog: catalog, start: start)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
#endif
