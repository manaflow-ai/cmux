#if os(iOS)
import CmuxAgentBrands
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Browse Folders…'s two screens on the Workspaces page: the first-use note ("“cmux” Can See
/// Folders on “<Mac>”", one OK button that goes on to the folders: T14's alert made inform-only by
/// T45, Aziz: "Everything should be allowed by default.") and the folder browser sheet. It reads
/// only `folders`, so a Mac update does not re-run it. `open` makes a workspace in a folder on a
/// Mac: a terminal, or an agent chat (`agent`) where `startsAgents` says that Mac's daemon starts
/// agent chats in any folder.
struct MacFolderPrompts: ViewModifier {
    let folders: MacFolderBrowsing
    var startsAgents: (_ macID: String) -> Bool = { _ in false }
    /// A folder chosen for a task (`Session.choosing`): the inline composer's folder chip.
    var choose: (_ path: String, _ macID: String) -> Void = { _, _ in }
    let open: (_ path: String, _ macID: String, _ agent: Bool) -> Void

    func body(content: Content) -> some View {
        content
            .alert(
                // Worded only while it is asked: this body runs each time the page's does, almost
                // always with nothing to ask, and wording the title cost most of one such pass
                // (116 of the 146 ms of stack samples of a late frame of a Chief conversation,
                // 2026-12-12; the frame's main thread took 21.5 ms of processor time).
                Self.title(asking: folders.asking),
                // The buttons answer with the alert they belong to: SwiftUI may clear the binding first.
                isPresented: Binding(get: { folders.asking != nil }, set: { if !$0 { folders.asking = nil } }),
                presenting: folders.asking
            ) { ask in
                // The cancel role: every way out of the note (OK, Escape) opens the folders.
                Button("OK", role: .cancel) { folders.acknowledge(ask) }
                    .accessibilityIdentifier("folders.ask.ok")
            } message: { ask in
                Text(Self.message(ask.macName))
            }
            .sheet(item: Binding(get: { folders.browsing }, set: { folders.browsing = $0 })) { session in
                MacFolderBrowser(folders: folders, session: session, startsAgents: startsAgents(session.macID)) { path, agent in
                    folders.browsing = nil
                    if session.choosing { choose(path, session.macID) } else { open(path, session.macID, agent) }
                }
            }
    }

    /// The note's title while it is asked, nothing while it is not (no alert shows then).
    static func title(asking: MacFolderBrowsing.Ask?) -> String {
        asking.map { title($0.macName) } ?? ""
    }

    /// "“cmux” Can See Folders on “Studio”": a note, not a question.
    static func title(_ macName: String) -> String {
        String(localized: "\u{201C}cmux\u{201D} Can See Folders on \u{201C}\(macName)\u{201D}")
    }

    static func message(_ macName: String) -> String {
        String(localized: "Browse the folders cmux can open on \(macName) and start a workspace in any of them. You can change this in Settings > Folders on Macs.")
    }
}

/// The folder browser: a navigation stack of one Mac's folders from its home folder. Folders open
/// on a tap; files and locked items show but don't open; New Terminal starts a terminal workspace in
/// the folder on screen, New Agent Chat an agent chat workspace there (any folder, as on the Mac).
/// Go to Folder… (the ⋯ menu, as Finder's ⇧⌘G) goes to a typed path: the compose panel's Open
/// Folder… row lives here when the Mac's folders can be browsed (Aziz, 2026-12-10).
struct MacFolderBrowser: View {
    let folders: MacFolderBrowsing
    let session: MacFolderBrowsing.Session
    var startsAgents = false
    let open: (_ path: String, _ agent: Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var showsHidden = false
    @State private var goingToFolder = false
    @State private var folderText = ""
    @State private var folderRefusal: String?

    var body: some View {
        NavigationStack(path: $path) {
            MacFolderPage(folders: folders, session: session, path: "~", first: true, showsHidden: $showsHidden,
                          startsAgents: startsAgents, goToFolder: askFolder, open: open)
                .navigationDestination(for: String.self) { folder in
                    MacFolderPage(folders: folders, session: session, path: folder, first: false, showsHidden: $showsHidden,
                                  startsAgents: startsAgents, goToFolder: askFolder, open: open)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .accessibilityIdentifier("folders.cancel")
                    }
                }
        }
        .accessibilityIdentifier("folders.sheet")
        .alert("Go to Folder", isPresented: $goingToFolder) {
            TextField("~/code/project", text: $folderText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("folders.goTo.path")
            Button("Cancel", role: .cancel) {}
            Button("Go") { goToFolder() }
                .disabled(WorkspaceFolderPath(folderText) == nil)
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("A folder on \(session.macName), starting with / or ~/.")
        }
        .alert("Can't open this folder", isPresented: Binding(get: { folderRefusal != nil }, set: { if !$0 { folderRefusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(folderRefusal ?? "")
        }
    }

    private func askFolder() {
        folderText = ""
        goingToFolder = true
    }

    /// The typed folder's page, on top of the stack: its New Terminal and New Agent Chat start there,
    /// and a folder the Mac doesn't have says so on that page.
    private func goToFolder() {
        guard let folder = WorkspaceFolderPath(folderText) else { return }
        if let refusal = folder.refusal(macName: session.macName) {
            folderRefusal = refusal
            return
        }
        path.append(folder.path)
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
    /// Go to Folder…: asks for a path (`MacFolderBrowser`).
    var goToFolder: () -> Void = {}
    let open: (_ path: String, _ agent: Bool) -> Void

    enum Load: Equatable {
        case loading
        case loaded(MacFolderListing)
        case failed(MacFolderError)
    }

    @State private var load: Load = .loading
    /// Search: narrows the open folder's items by name (Aziz, 2026-12-21).
    @State private var query = ""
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
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text("Search \(title)"))
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Go to Folder…", systemImage: "folder.badge.questionmark", action: goToFolder)
                            .accessibilityIdentifier("folders.goTo")
                        Toggle(isOn: $showsHidden) {
                            Label("Show Hidden Items", systemImage: "eye")
                        }
                        .accessibilityIdentifier("folders.showHidden")
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .accessibilityIdentifier("folders.more")
                }
            }
            .cmuxMobileSafeAreaBar(edge: .bottom) { openBar }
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
            } else if listing.matching(query).isEmpty {
                ContentUnavailableView.search(text: query)
                    .accessibilityIdentifier("folders.noMatches")
            } else {
                rows(listing)
            }
        }
    }

    private func rows(_ listing: MacFolderListing) -> some View {
        List {
            Section {
                ForEach(listing.matching(query)) { entry in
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
            // A few lines, each its own sentence or settings path: one Text, not a list.
            Text(lines.joined(separator: "\n\n"))
            .accessibilityIdentifier("folders.footer")
        }
    }

    /// New Agent Chat and New Terminal, the folder on screen's two ways to start a workspace: two
    /// glass buttons under the list, each its own glass with its whole title. Side by side, capsules
    /// of one width, when both titles fit, New Terminal the prominent one at the trailing end; else
    /// one above the other, rounded rectangles of one height, New Terminal on top (a narrow screen, a
    /// large text size, a longer language). Not toolbar items: a toolbar never wraps or shrinks its
    /// items, so there a bordered New Agent Chat drew a second fill inside the item's glass and was
    /// cut to "…", and at large text sizes New Terminal went into the bar's "…" overflow.
    /// `safeAreaBar` keeps the scroll edge effect under them.
    @ViewBuilder private var openBar: some View {
        if session.choosing { chooseBar } else { startBar }
    }

    /// Choosing a folder for a task: one button, Use This Folder, that hands the folder on screen
    /// back to the composer (its task starts there when it is sent).
    private var chooseBar: some View {
        Button {
            if let listing { open(listing.path, true) }
        } label: {
            Text(Self.useFolderTitle)
                .multilineTextAlignment(.center)
                .modifier(OnAccentInk())
                .frame(maxWidth: .infinity)
        }
        .cmuxMobileGlassButtonStyle(prominent: true)
        .buttonBorderShape(.capsule)
        .tint(theme.colors.accent.color)
        .disabled(listing == nil)
        .controlSize(.large)
        .padding(.horizontal)
        .padding(.bottom, 8)
        .accessibilityIdentifier("folders.choose")
        .accessibilityHint(Text(Self.useFolderHint))
    }

    private var startBar: some View {
        ViewThatFits(in: .horizontal) {
            EqualButtons(axis: .horizontal, spacing: 12) {
                if startsAgents { agentChatButton }
                terminalButton
            }
            .buttonBorderShape(.capsule)
            EqualButtons(axis: .vertical, spacing: 10) {
                terminalButton
                if startsAgents { agentChatButton }
            }
            .buttonBorderShape(.roundedRectangle)
        }
        .controlSize(.large)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var agentChatButton: some View {
        Button {
            if let listing { open(listing.path, true) }
        } label: {
            // The person's most used agents' trio leads the title, as on every New Agent Chat button.
            HStack(spacing: 8) {
                let agents = NewChatTrios.shared.agents(mac: session.macID)
                if !agents.isEmpty {
                    AgentTrioMark(agents: agents, size: 15)
                }
                Text(Self.newAgentChatTitle)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .cmuxMobileGlassButtonStyle()
        .disabled(listing == nil)
        .accessibilityIdentifier("folders.openAgent")
        .accessibilityHint(Text(Self.newAgentChatHint(session.macName)))
    }

    private var terminalButton: some View {
        Button {
            if let listing { open(listing.path, false) }
        } label: {
            Text(Self.newTerminalTitle)
                .multilineTextAlignment(.center)
                .modifier(OnAccentInk())
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .cmuxMobileGlassButtonStyle(prominent: true)
        // The accent fill and its ink, a pair: the default accent is white in dark mode, where the
        // style's own white title vanished on it.
        .tint(theme.colors.accent.color)
        .disabled(listing == nil)
        .accessibilityIdentifier("folders.open")
        .accessibilityHint(Text(Self.newTerminalHint(session.macName)))
    }

    static var useFolderTitle: String {
        String(localized: "mobile.folders.useFolder", defaultValue: "Use This Folder", bundle: .module)
    }

    static var useFolderHint: String {
        String(localized: "mobile.folders.useFolder.hint", defaultValue: "The new task runs in this folder", bundle: .module)
    }

    static var newAgentChatTitle: String {
        String(localized: "mobile.folders.newAgentChat", defaultValue: "New Agent Chat", bundle: .module)
    }

    static var newTerminalTitle: String {
        String(localized: "mobile.folders.newTerminal", defaultValue: "New Terminal", bundle: .module)
    }

    static func newAgentChatHint(_ macName: String) -> String {
        String(localized: "mobile.folders.newAgentChat.hint",
               defaultValue: "Starts an agent chat in a new workspace in this folder on \(macName)", bundle: .module)
    }

    static func newTerminalHint(_ macName: String) -> String {
        String(localized: "mobile.folders.newTerminal.hint",
               defaultValue: "Starts a terminal in a new workspace in this folder on \(macName)", bundle: .module)
    }

    /// Why some items don't open, and what the Mac left out.
    static func footerLines(_ listing: MacFolderListing, macName: String) -> [String] {
        var lines: [String] = []
        let locked = listing.entries.compactMap { entry in entry.privacyAccess.map { (entry, $0) } }
        // Folders their own Files & Folders switch opens (a Mac that names it): which ones, and where.
        var named: [String] = []
        for (entry, access) in locked {
            guard case .filesAndFolders(let kind) = access else { continue }
            let name = kind.flatMap(MacPrivacyAccess.folderName(kind:)) ?? entry.name
            if !named.contains(name) { named.append(name) }
        }
        if !named.isEmpty {
            lines.append(MacPrivacyAccess.allowTitle(folders: named, macName: macName))
            lines.append(MacPrivacyAccess.filesAndFolders(kind: nil).settingsPath)
        }
        if locked.contains(where: { $0.1 == .fullDisk }) {
            lines.append(String(localized: "Folders macOS protects, such as Desktop and Documents, open after you give cmux Full Disk Access on \(macName): System Settings > Privacy & Security > Full Disk Access."))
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
        case "privacy" where error.access != .fullDisk && error.access != nil: MacPrivacyAccess.needsFilesAndFolders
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
        case .privacy:
            if case .filesAndFolders = entry.privacyAccess { return MacPrivacyAccess.needsFilesAndFolders }
            return String(localized: "Needs Full Disk Access")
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

/// A prominent button's title in the accent's ink (``CmuxMobileColors/onAccent``), so it reads on
/// the accent fill in both appearances; disabled, the style's own dimmed title.
private struct OnAccentInk: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if isEnabled {
            content.foregroundStyle(theme.colors.onAccent.color)
        } else {
            content
        }
    }
}

/// Buttons of one size, the size the largest one needs: side by side, each as wide as the widest
/// title needs and together the width offered; or one above the other, the full width, each as tall
/// as the tallest (HIG, Buttons: "Use the same height for vertical stacks of one- and two-line text
/// buttons"). Side by side, its ideal width is the widest button's times the count, so
/// `ViewThatFits` takes it only where no title is cut.
private struct EqualButtons: Layout {
    var axis: Axis
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let count = CGFloat(subviews.count), gaps = spacing * (count - 1)
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let widest = ideal.map(\.width).max() ?? 0
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        switch axis {
        case .horizontal:
            return CGSize(width: max(widest * count + gaps, offered ?? 0), height: ideal.map(\.height).max() ?? 0)
        case .vertical:
            let width = offered ?? widest
            let tallest = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }.max() ?? 0
            return CGSize(width: width, height: tallest * count + gaps)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let count = CGFloat(subviews.count), gaps = spacing * (count - 1)
        let size = axis == .horizontal
            ? CGSize(width: (bounds.width - gaps) / count, height: bounds.height)
            : CGSize(width: bounds.width, height: (bounds.height - gaps) / count)
        for (index, subview) in subviews.enumerated() {
            let step = CGFloat(index)
            let origin = axis == .horizontal
                ? CGPoint(x: bounds.minX + step * (size.width + spacing), y: bounds.minY)
                : CGPoint(x: bounds.minX, y: bounds.minY + step * (size.height + spacing))
            subview.place(at: origin, anchor: .topLeading, proposal: ProposedViewSize(size))
        }
    }
}
#endif
