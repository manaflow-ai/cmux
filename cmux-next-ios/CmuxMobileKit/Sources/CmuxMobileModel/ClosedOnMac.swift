import Foundation

/// A tab or workspace the person is using that closes under them (T50, Aziz 2026-12-05: "when a tab
/// I'm using or workspace I'm using closes while I'm using it on the iOS app, handle it gracefully").
///
/// The Mac says a close happened (its `tab-closed`, `pane-closed`, `screen-closed` and
/// `workspace-closed` events, read by the workspace projection), and why when it knows (a
/// `surface-exited` first: the program in it ended). That is a close: what shows it lands at once.
/// A list that only lacks something (a reconnect's partial list, a Mac that went to sleep) is not:
/// the screen keeps what it shows, and lets it go only once a linked Mac has left it out past the
/// reconnect grace. This ledger is the one place a screen asks "did the Mac close it?".
public struct ClosedLedger: Equatable, Sendable {
    /// Why the Mac closed it, as far as the Mac said.
    public enum Cause: String, Equatable, Sendable {
        /// Closed on the Mac's side: its window, its CLI, or another device. The Mac's events do not
        /// say which client closed it, so the notice names the Mac only.
        case closed
        /// The program in the tab ended and the Mac closed the tab (close on exit).
        case processExited
    }

    struct Entry: Equatable, Sendable {
        var cause: Cause
        var at: Date
        /// The workspace a closed tab was in (nil: a workspace entry).
        var workspace: String?
    }

    /// How long a close is remembered: a screen on what closed reads it at once (its list
    /// changes with it), so this is only long enough for one that waits (a chat's page, the app
    /// coming back from the background) and short enough that an id a restarted Mac hands out
    /// again (`s<surface>`) is not taken for the closed one.
    public static let memory: TimeInterval = 120
    /// The most entries kept of each kind (the oldest go first).
    static let limit = 512

    private(set) var tabs: [String: Entry] = [:]
    private(set) var workspaces: [String: Entry] = [:]

    public init() {}

    /// Notes what one publication of the Mac closed. `tabs`: tab id to its workspace id.
    public mutating func note(tabs closedTabs: [String: String], workspaces closedWorkspaces: Set<String>,
                              exited: Set<String> = [], at now: Date) {
        forget(before: now.addingTimeInterval(-Self.memory))
        for (tab, workspace) in closedTabs {
            tabs[tab] = Entry(cause: exited.contains(tab) ? .processExited : .closed, at: now, workspace: workspace)
        }
        for workspace in closedWorkspaces {
            // Its last tab's program ended and took it (close on exit): that is why it closed.
            let ended = closedTabs.contains { $0.value == workspace && exited.contains($0.key) }
            workspaces[workspace] = Entry(cause: ended ? .processExited : .closed, at: now, workspace: nil)
        }
        trim(&tabs)
        trim(&workspaces)
    }

    /// Whether, and why, the Mac closed tab `id` (nil: it did not say it did).
    public func tab(_ id: String) -> Cause? { tabs[id]?.cause }

    /// Whether the Mac closed workspace `id`.
    public func workspace(_ id: String) -> Cause? { workspaces[id]?.cause }

    public var isEmpty: Bool { tabs.isEmpty && workspaces.isEmpty }

    private mutating func forget(before cutoff: Date) {
        tabs = tabs.filter { $0.value.at >= cutoff }
        workspaces = workspaces.filter { $0.value.at >= cutoff }
    }

    private func trim(_ entries: inout [String: Entry]) {
        guard entries.count > Self.limit else { return }
        let oldest = entries.sorted { $0.value.at < $1.value.at }.prefix(entries.count - Self.limit).map(\.key)
        for key in oldest { entries[key] = nil }
    }
}

/// What the phone says once, after it moved the person off something that closed: a short line in
/// the screen's top toast ("“server” was closed on Mac Studio"), and Copy Draft when the person had
/// typed something there. Never an alert: nothing is lost (the draft is offered), so nothing asks.
public struct CloseNotice: Equatable, Sendable, Identifiable {
    public enum Subject: Equatable, Sendable {
        case tab
        case workspace
    }

    /// What decides the line's words: the Mac said it closed it (and why), or a linked Mac has
    /// left it out past the reconnect grace without saying (`gone`).
    public enum Reason: Equatable, Sendable {
        case closed(ClosedLedger.Cause)
        case gone
    }

    public let id: UUID
    public var subject: Subject
    /// The tab's or workspace's name as the phone showed it.
    public var title: String
    public var macName: String
    public var reason: Reason
    /// What the person had typed there and not sent (trimmed empty: nil).
    public var draft: String?
    /// The Mac it closed on: while that Mac's link is down, its connection line comes first (the
    /// notice waits under it), so a notice never hides that the Mac went away.
    public var macID: String?
    /// The closed tab's or workspace's id: a later word from the Mac on why (its program ended)
    /// updates this line instead of saying it twice.
    public var subjectID: String?

    public init(subject: Subject, title: String, macName: String, reason: Reason, draft: String? = nil,
                macID: String? = nil, subjectID: String? = nil, id: UUID = UUID()) {
        self.id = id
        self.subject = subject
        self.title = title
        self.macName = macName
        self.reason = reason
        self.macID = macID
        self.subjectID = subjectID
        let trimmed = draft?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.draft = trimmed.isEmpty ? nil : draft
    }

    /// This notice taking the place of `older` (one slot, newest wins): the older one's unsent
    /// text comes along, so a second close in a row never drops what the first one kept.
    public func replacing(_ older: CloseNotice?) -> CloseNotice {
        guard let kept = older?.draft, older?.id != id else { return self }
        var merged = self
        if let draft, draft != kept {
            merged.draft = kept + "\n\n" + draft
        } else {
            merged.draft = kept
        }
        return merged
    }

    /// The one line: where it closed and, when the Mac said, why. A nameless one reads by its kind.
    public var text: String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let mac = macName
        if name.isEmpty {
            let workspace = subject == .workspace
            switch reason {
            case .closed(.closed):
                return workspace
                    ? String(localized: "mobile.closed.workspace.unnamed", defaultValue: "A workspace was closed on \(mac)", bundle: .module)
                    : String(localized: "mobile.closed.tab.unnamed", defaultValue: "A tab was closed on \(mac)", bundle: .module)
            case .closed(.processExited):
                return String(localized: "mobile.closed.exited.unnamed", defaultValue: "A tab closed when its process exited", bundle: .module)
            case .gone:
                return workspace
                    ? String(localized: "mobile.closed.workspace.gone.unnamed", defaultValue: "A workspace is no longer on \(mac)", bundle: .module)
                    : String(localized: "mobile.closed.tab.gone.unnamed", defaultValue: "A tab is no longer on \(mac)", bundle: .module)
            }
        }
        switch reason {
        case .closed(.closed):
            return String(localized: "mobile.closed.onMac", defaultValue: "“\(name)” was closed on \(mac)", bundle: .module)
        case .closed(.processExited):
            return String(localized: "mobile.closed.exited", defaultValue: "“\(name)” closed when its process exited", bundle: .module)
        case .gone:
            return String(localized: "mobile.closed.gone", defaultValue: "“\(name)” is no longer on \(mac)", bundle: .module)
        }
    }

    /// The draft's line under the text, when there is one.
    public var detail: String? {
        draft == nil ? nil : String(localized: "mobile.closed.draftKept", defaultValue: "Your unsent text is kept until you dismiss this.", bundle: .module)
    }

    /// The button's title (nil: no draft, no button).
    public var actionTitle: String? {
        draft == nil ? nil : String(localized: "mobile.closed.copyText", defaultValue: "Copy Text", bundle: .module)
    }

    /// How long it stays: a line with nothing to keep goes on its own, after long enough to read
    /// why the screen moved (6 s at least, more for a long name); one that holds the person's
    /// unsent text stays until they copy it or dismiss it (it is the only copy).
    public var lifetime: Duration? {
        draft == nil ? .seconds(min(12, max(6, Double(text.split(whereSeparator: \.isWhitespace).count) / 3))) : nil
    }

    /// The symbol beside the line: the warning triangle for every close, a tab's or a workspace's,
    /// named or not, closed on the Mac, gone, or its program ended (T64, Aziz 2026-12-07: "better
    /// off being a triangle /!\ as it's simpler and more familiar"): one familiar symbol for
    /// "what you were looking at went away". The same name as CmuxMobileDesign's
    /// `ToastSymbol.warning` (this module does not link the design module), which reads "Warning"
    /// to VoiceOver.
    public var symbol: String { Self.warningSymbol }

    /// `ToastSymbol.warning`'s name, pinned equal to it by `ToastWarningSymbolTests`.
    public static let warningSymbol = "exclamationmark.triangle"
}

extension AppStore {
    /// Notes what one publication of `macID`'s list closed (the workspace projection's close events).
    /// `tabs`: tab id to its workspace id. `exited`: the tabs whose program ended just before.
    public func noteClosed(macID: String, tabs: [String: String], workspaces: Set<String>, exited: Set<String> = []) {
        guard !tabs.isEmpty || !workspaces.isEmpty else { return }
        var ledger = closedOnMac[macID] ?? ClosedLedger()
        ledger.note(tabs: tabs, workspaces: workspaces, exited: exited, at: now())
        closedOnMac[macID] = ledger
        closedRevision &+= 1
        // The workspace on screen keeps its row a moment, so the list it goes back to shows the row go.
        if let shown = workspaceOnScreen.map(resolvedWorkspaceID) {
            for id in workspaces where resolvedWorkspaceID(id) == shown { heldClosedRows.insert(id) }
        }
    }

    /// Whether, and why, `macID`'s Mac closed tab `id`.
    public func closedTab(_ id: String, macID: String) -> ClosedLedger.Cause? { closedOnMac[macID]?.tab(id) }

    /// Whether `macID`'s Mac closed workspace `id`.
    public func closedWorkspace(_ id: String, macID: String) -> ClosedLedger.Cause? { closedOnMac[macID]?.workspace(id) }

    /// The closed workspace the person was in is off screen now: its held row goes from the list
    /// (the list animates it away).
    /// The list is the screen again (no workspace page is up): every held row goes. A workspace
    /// closed under a page pushed over its screen never hears its screen go (it went when the
    /// page was pushed), so the list lets its row go here.
    public func releaseHeldClosedRows() {
        for id in heldClosedRows { releaseClosedRow(id) }
    }

    public func releaseClosedRow(_ id: String, macID: String? = nil) {
        guard heldClosedRows.remove(id) != nil else { return }
        if let index = workspaces.firstIndex(where: { $0.id == id && (macID == nil || $0.macID == macID) }) {
            workspaces.remove(at: index)
        }
    }
}
