#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Browse Folders…'s two screens on the Workspaces page: the first-use alert ("Allow “cmux” to see
/// folders on “<Mac>”?", HIG Alerts: a question title, a verb on each button, Don't Allow as the
/// cancel button on the leading side) and the folder browser sheet. It reads only `folders`, so a
/// Mac update does not re-run it. `open` makes a workspace in a folder on a Mac: a terminal, or an
/// agent chat (`agent`) where `startsAgents` says that Mac's agents start from a phone.
struct MacFolderPrompts: ViewModifier {
    let folders: MacFolderBrowsing
    var startsAgents: (_ macID: String) -> Bool = { _ in false }
    let open: (_ path: String, _ macID: String, _ agent: Bool) -> Void

    func body(content: Content) -> some View {
        content
            .alert(
                Self.title(folders.asking?.macName ?? ""),
                // The buttons answer with the alert they belong to: SwiftUI may clear the binding first.
                isPresented: Binding(get: { folders.asking != nil }, set: { if !$0 { folders.asking = nil } }),
                presenting: folders.asking
            ) { ask in
                Button("Don't Allow", role: .cancel) { folders.answer(allow: false, to: ask) }
                    .accessibilityIdentifier("folders.ask.deny")
                Button("Allow") { folders.answer(allow: true, to: ask) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("folders.ask.allow")
            } message: { ask in
                Text(Self.message(ask.macName))
            }
            .sheet(item: Binding(get: { folders.browsing }, set: { folders.browsing = $0 })) { session in
                MacFolderBrowser(folders: folders, session: session, startsAgents: startsAgents(session.macID)) { path, agent in
                    folders.browsing = nil
                    open(path, session.macID, agent)
                }
            }
    }

    /// "Allow “cmux” to see folders on “Studio”?", as iOS asks for an app's access.
    static func title(_ macName: String) -> String {
        String(localized: "Allow \u{201C}cmux\u{201D} to see folders on \u{201C}\(macName)\u{201D}?")
    }

    static func message(_ macName: String) -> String {
        String(localized: "Browse the folders cmux can open on \(macName) and start a workspace in any of them. Folders with keys and settings, such as .ssh, stay hidden. You can change this in Settings > Folders on Macs.")
    }
}

/// The folder browser: a navigation stack of one Mac's folders from its home folder. Folders open
/// on a tap; files and locked items show but don't open; Open in New Workspace starts a terminal
/// workspace in the folder on screen, New Agent Chat an agent chat there (any folder, as on the Mac).
struct MacFolderBrowser: View {
    let folders: MacFolderBrowsing
    let session: MacFolderBrowsing.Session
    var startsAgents = false
    let open: (_ path: String, _ agent: Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var showsHidden = false

    var body: some View {
        NavigationStack(path: $path) {
            MacFolderPage(folders: folders, session: session, path: "~", first: true, showsHidden: $showsHidden,
                          startsAgents: startsAgents, open: open)
                .navigationDestination(for: String.self) { folder in
                    MacFolderPage(folders: folders, session: session, path: folder, first: false, showsHidden: $showsHidden,
                                  startsAgents: startsAgents, open: open)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .accessibilityIdentifier("folders.cancel")
                    }
                }
        }
        .accessibilityIdentifier("folders.sheet")
    }
}

/// One folder of the Mac: its items, or why they aren't here.
struct MacFolderPage: View {
    let folders: MacFolderBrowsing
    let session: MacFolderBrowsing.Session
    let path: String
    /// The browser's first page: it sends the person's Allow to the Mac when the Mac lacks it.
    let first: Bool
    @Binding var showsHidden: Bool
    var startsAgents = false
    let open: (_ path: String, _ agent: Bool) -> Void

    enum Load: Equatable {
        case loading
        case loaded(MacFolderListing)
        case failed(MacFolderError)
    }

    @State private var load: Load = .loading
    /// A failure that heals by itself (`MacFolderRetry.isTransient`) is said only once it has lasted
    /// the shared bound; until then the page keeps what it showed while it reads again.
    @State private var quiet = QuietStatusGate()

    private var listing: MacFolderListing? {
        if case .loaded(let listing) = load { return listing }
        return nil
    }

    private var title: String {
        guard let listing else { return path == "~" ? String(localized: "Home") : (path as NSString).lastPathComponent }
        if listing.path == listing.home { return String(localized: "Home") }
        return listing.path == "/" ? session.macName : (listing.path as NSString).lastPathComponent
    }

    var body: some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Toggle(isOn: $showsHidden) {
                            Label("Show Hidden Items", systemImage: "eye")
                        }
                        .accessibilityIdentifier("folders.showHidden")
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .accessibilityIdentifier("folders.more")
                }
                if startsAgents {
                    ToolbarItem(placement: .bottomBar) {
                        Button {
                            if let listing { open(listing.path, true) }
                        } label: {
                            Text("New Agent Chat")
                        }
                        .buttonStyle(.bordered)
                        .disabled(listing == nil)
                        .accessibilityIdentifier("folders.openAgent")
                        .accessibilityHint(Text("Starts an agent chat in this folder on \(session.macName)"))
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        if let listing { open(listing.path, false) }
                    } label: {
                        Text("Open in New Workspace")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(listing == nil)
                    .accessibilityIdentifier("folders.open")
                    .accessibilityHint(Text("Starts a terminal workspace in this folder on \(session.macName)"))
                }
            }
            // Reads until it has an answer, again and again with backoff while the page is shown
            // (no Try Again: `MacFolderRetry`); leaving the page cancels it.
            .task(id: showsHidden) { await keepReading() }
    }

    @ViewBuilder private var content: some View {
        switch load {
        case .loading:
            // Nothing until the listing comes (ios-placeholder-bounds: last-known state or
            // nothing); a folder read again keeps its last listing (`keepReading`).
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("folders.loading")
        case .failed(let error) where MacFolderRetry.isTransient(error) && !quiet.isShown:
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("folders.loading")
        case .failed(let error):
            ContentUnavailableView {
                Label(Self.errorTitle(error), systemImage: Self.errorSymbol(error))
            } description: {
                Text(error.message)
            }
            .accessibilityIdentifier("folders.error.\(error.code)")
        case .loaded(let listing):
            if listing.entries.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder",
                                       description: Text(showsHidden ? "This folder has no items." : "This folder has no visible items."))
                    .accessibilityIdentifier("folders.empty")
            } else {
                rows(listing)
            }
        }
    }

    private func rows(_ listing: MacFolderListing) -> some View {
        List {
            Section {
                ForEach(listing.entries) { entry in
                    row(entry, in: listing)
                }
            } header: {
                Text(verbatim: listing.displayPath)
                    .textCase(nil)
                    .accessibilityIdentifier("folders.path")
            } footer: {
                footer(listing)
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("folders.list")
    }

    @ViewBuilder private func row(_ entry: MacFolderListing.Entry, in listing: MacFolderListing) -> some View {
        if entry.kind == .folder, entry.locked == nil {
            NavigationLink(value: listing.path(of: entry)) {
                MacFolderRow(entry: entry)
            }
            .accessibilityIdentifier("folders.row.\(entry.name)")
        } else {
            MacFolderRow(entry: entry)
                .accessibilityIdentifier(entry.locked == nil ? "folders.row.\(entry.name)" : "folders.locked.\(entry.name)")
        }
    }

    @ViewBuilder private func footer(_ listing: MacFolderListing) -> some View {
        let lines = Self.footerLines(listing, macName: session.macName)
        if !lines.isEmpty {
            // At most three lines, each its own sentence: one Text, not a list.
            Text(lines.joined(separator: "\n\n"))
            .accessibilityIdentifier("folders.footer")
        }
    }

    /// Why some items don't open, and what the Mac left out.
    static func footerLines(_ listing: MacFolderListing, macName: String) -> [String] {
        var lines: [String] = []
        if listing.entries.contains(where: { $0.locked == .privacy }) {
            lines.append(String(localized: "Folders macOS protects, such as Desktop and Documents, open after you give cmux Full Disk Access on \(macName): System Settings > Privacy & Security > Full Disk Access."))
        }
        if listing.entries.contains(where: { $0.locked == .private }) {
            lines.append(String(localized: "Folders with keys and settings, such as .ssh and Library, never open on iPhone."))
        }
        if listing.truncated {
            lines.append(String(localized: "Showing the first \(listing.entries.count) items."))
        }
        return lines
    }

    static func errorTitle(_ error: MacFolderError) -> String {
        switch error.code {
        case "off": String(localized: "Folder Browsing Is Off")
        case "unknown_service": String(localized: "Update cmux on Your Mac")
        case "privacy": String(localized: "Needs Full Disk Access")
        case "not_found": String(localized: "Folder Not Found")
        case "offline", "timeout": String(localized: "Can't Reach Your Mac")
        default: String(localized: "Can't Open This Folder")
        }
    }

    static func errorSymbol(_ error: MacFolderError) -> String {
        switch error.code {
        case "off", "not_granted": "hand.raised"
        case "privacy", "forbidden": "lock"
        case "offline", "timeout": "wifi.exclamationmark"
        case "unknown_service": "arrow.down.circle"
        default: "exclamationmark.triangle"
        }
    }

    /// Reads the folder until the Mac answers with a listing, waiting `MacFolderRetry.delay` between
    /// tries. A transient failure keeps a listing already shown; any failure stays on screen (quietly,
    /// or at once when the person can act on it) until a later try succeeds.
    private func keepReading() async {
        if listing == nil { load = .loading }
        var attempt = 0
        while !Task.isCancelled {
            do {
                let listing = first
                    ? try await folders.open(path, hidden: showsHidden, on: session.macID, macName: session.macName)
                    : try await folders.list(path, hidden: showsHidden, on: session.macID, macName: session.macName)
                load = .loaded(listing)
                quiet.update(down: false)
                return
            } catch is CancellationError {
                return
            } catch {
                let failure = error as? MacFolderError
                    ?? MacFolderError(code: "error", message: String(localized: "Couldn't load folders from \(session.macName)."))
                let transient = MacFolderRetry.isTransient(failure)
                quiet.update(down: transient)
                if !(transient && listing != nil) { load = .failed(failure) }
            }
            attempt += 1
            // Backoff between reads while the page is shown (not a sync wait).
            do { try await Task.sleep(for: MacFolderRetry.delay(attempt: attempt, jitter: .random(in: 0...1))) } catch { return }
        }
    }
}

/// A folder item: its symbol, name, and size or date; a lock when it never opens here.
struct MacFolderRow: View {
    let entry: MacFolderListing.Entry

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(entry.kind == .folder ? AnyShapeStyle(TintShapeStyle.tint) : AnyShapeStyle(theme.colors.label2.color))
                .frame(minWidth: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.name)
                    .foregroundStyle(entry.locked == nil ? theme.colors.label.color : theme.colors.label2.color)
                    .lineLimit(2)
                if let detail {
                    Text(detail)
                        .font(theme.type.meta)
                        .foregroundStyle(theme.colors.label2.color)
                }
            }
            Spacer(minLength: 8)
            if entry.locked != nil {
                Image(systemName: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(theme.colors.label2.color)
                    .accessibilityHidden(true)
            }
        }
        .opacity(entry.hidden ? 0.75 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(accessibilityValue))
    }

    private var symbol: String {
        switch entry.kind {
        case .folder: entry.locked == nil ? "folder.fill" : "folder"
        case .file: "doc"
        case .link: "arrow.up.right.square"
        case .other: "questionmark.square.dashed"
        }
    }

    private var detail: String? {
        switch entry.locked {
        case .private: return String(localized: "Private")
        case .privacy: return String(localized: "Needs Full Disk Access")
        case nil: break
        }
        var parts: [String] = []
        if entry.kind == .file, let size = entry.size { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        if let ms = entry.modifiedMs {
            parts.append(Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .omitted))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var accessibilityValue: String {
        switch entry.kind {
        case .folder: String(localized: "Folder")
        case .file: String(localized: "File")
        case .link: String(localized: "Link")
        case .other: String(localized: "Item")
        }
    }
}
#endif
