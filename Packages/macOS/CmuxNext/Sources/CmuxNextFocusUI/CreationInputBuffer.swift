public import AppKit

/// The keys of one window's pending creations or awaited surface, in typing order.
@MainActor
public final class CreationInputBuffer {
    /// A ticket names its buffer too: a buffer flushed early never takes a later buffer's ticket of the same number.
    public struct Ticket: Hashable { fileprivate let id: Int; fileprivate let owner: ObjectIdentifier }

    /// The held keys in typing order, each with the creation it was typed for (its lane): the creation whose tab the
    /// focus named when the key was typed (the pane the person saw get the focus), nil for none. A key goes only to
    /// its own creation's terminal, never to another creation's (P0 1193: after Cmd-D, keys, Cmd-D, keys, the first
    /// new terminal ran the second one's keys while the second's focus was on its way). `pane`: the pane that had the focus at the key's press (nil: not known), or, for a key that the hold keeps for a new workspace's terminal, that terminal's pane from the time the hold gives the key to it (``bindNewWorkspaceKeys(to:machine:paneOf:)``); it stays with the key at each place where a key leaves this list or comes back (the tab keys' rule, ``reduceTabKeys(dropsLoneClose:kind:)``).
    private var events: [(event: NSEvent, creation: Int?, pane: String?)] = []
    private var laneTabs: [Int: String] = [:] // creation's provisional tab, kept after reply
    private var laneMachines: [Int: String] = [:] // machine each creation's terminal is on, when known
    private var adopted = 0, leavesPane = false // lanes adopted from another hold (`prepend(_:issuer:)`); a creation of this hold can move the focused pane (``makerRunsNow``)
    private var pending: [Int: UInt64] = [:]
    private var awaited: Set<UInt64> = []
    private var earlyTabs: [Int: String] = [:] // pending creations whose view takes keys before reply
    private var tabs: [Int: String] = [:] // pending creations' provisional tabs, by ticket
    private var madeTabs: Set<String> = [] // every tab a creation of this hold shows (`keepsKeysFromLeftPage`)
    var newTerminals = NewTerminalKeys() // `open(..., newTerminal: true)` creations
    private var workspaceTickets: Set<Int> = [] // `open(..., newWorkspace: true)` tickets until failure/cancel
    private var madeWorkspaces: [Int: String] = [:] // workspace each new-workspace ticket made after reply
    private var movedOnFrom: Set<Int> = [] // new workspaces the person moved on from (`personMovedOn()`)
    private var failedWorkspaces: Set<Int> = [] // new workspaces whose create failed (`personLeftEveryCreation`)
    private var strandedWorkspaces: Set<Int> = [] // past reply bound with no eligible press terminal (dogfood v2.2.3, m12)
    private var pressLanes: [Int: (lane: HeldLane, personMoves: UInt64)] = [:] // press-time terminal + focus count (#35275)
    private var pressDelivered: Set<Int> = [] // tickets delivered to their press-time terminal at reply bound
    public private(set) var untypedTerminalKeys = 0 // keys for a new workspace's terminal that no terminal could take
    public var replyWaitLimit: Duration = replyWaitBound
    public var onBound: (@MainActor (CreationInputBuffer, Bound) -> Void)?
    public private(set) var newestGeneration: UInt64?
    private var nextID = 0
    public let began: ContinuousClock.Instant
    private var repliedAt: ContinuousClock.Instant?
    var lastReplyAt: ContinuousClock.Instant? { repliedAt }
    private var newestOpenedAt: ContinuousClock.Instant?
    private(set) var newestCreation = 0 // never a close's read (`openClose`)

    public init(began: ContinuousClock.Instant) { self.began = began }

    public var isResolved: Bool { pending.isEmpty }
    /// A creation opened in this hold: only its reply (or the request timeout) ends it.
    public var holdsCreation: Bool { nextID > 0 }
    /// A creation of this hold still waits for its reply: until then its keys never expire.
    public var hasPendingCreation: Bool { !pending.isEmpty }
    public var isEmpty: Bool { events.isEmpty }
    /// How many creations this hold opened: a key run again that opened another one changes it.
    public var openedCount: Int { nextID }

    /// `earlyTab`: the tab of the new terminal's view when that view takes keys before the reply
    /// (its keys reach the daemon by terminal id, which queues them, cx-wb5.78).
    /// `tab`: the provisional tab the creation shows, so a close of it can cancel the hold (`cancel(tab:)`).
    /// `machine`: the machine the creation's terminal is on (its keys reach it there when its view is gone). `newTerminal`: a New Terminal Tab, which owns the keys typed for it (``NewTerminalKeys``); `standInSends`: its stand-in's view sends keys by the terminal's id before the daemon made it.
    /// `typesIntoTab`: false for a tab that is no terminal (a new browser tab): a close of `tab` still cancels it, but no key is bound to it as a terminal's (its keys run again into what has the keyboard, its omnibar). `staysInPane`: the creation makes a tab in a pane that stays the focused one (``makerRunsNow``).
    /// `newWorkspace`: the creation makes a new workspace with its terminal; the keys typed for it wait until the window
    /// shows that workspace with its terminal, also after the person left it (``shownWorkspaceToWaitFor``,
    /// ``leftWorkspaceWithKeys``), and are dropped when it fails or has not shown by the hold's limit
    /// (``resolve(_:awaitsFocus:workspace:)``, ``dropKeys(ofWorkspacesOtherThan:)``); at the reply bound they go into the
    /// press terminal if the person did not move, else nowhere (``endReplyWait(personMoves:shows:)``, cmux-ad m12).
    /// `at`: when the creation began (tests pass an earlier time).
    /// `pressTerminal`, `personMoves`: a new workspace's: the terminal that had the keyboard at the press, and the count of
    /// the person's focus choices then (``FocusState/personMoveSeq``, ``pressLanes``).
    public func open(generation: UInt64, earlyTab: String? = nil, tab: String? = nil, machine: String? = nil, newWorkspace: Bool = false,
                     newTerminal: Bool = false, standInSends: Bool = true, typesIntoTab: Bool = true, staysInPane: Bool = false, pressTerminal: HeldLane? = nil, personMoves: UInt64 = 0, at start: ContinuousClock.Instant = .now) -> Ticket {
        nextID += 1; if !staysInPane { leavesPane = true }
        (newestCreation, newestOpenedAt) = (nextID, start)
        if newWorkspace, let pressTerminal { pressLanes[nextID] = (pressTerminal, personMoves) }
        armReplyBound()
        pending[nextID] = generation
        newestGeneration = generation
        if newWorkspace { workspaceTickets.insert(nextID) }
        if newTerminal { newTerminals.tickets.insert(nextID); laneMachines[nextID] = machine; if !standInSends { newTerminals.silentStandIns.insert(nextID) } }
        if let earlyTab { earlyTabs[nextID] = earlyTab }
        if let tab { tabs[nextID] = tab; if typesIntoTab { (laneTabs[nextID], laneMachines[nextID]) = (tab, machine) } }
        if let tab { madeTabs.insert(tab) }
        return Ticket(id: nextID, owner: ObjectIdentifier(self))
    }

    /// Whether a key that makes another tab in its pane (``TabKey/makes``: Ctrl-`, Cmd-T) runs now, in its own turn, and never waits in this hold (create-burst, 2026-12-07: a fast or held Ctrl-` made one tab for each round trip of the daemon, and went on after the last key). Each creation of the hold makes a tab in a pane that stays the focused one, so the key's pane and its tabs are there now and it needs no reply. A split, a new workspace and a close's read move the focus, and a hold for a cold surface or page has no creation: their keys wait as before.
    /// And no key held now runs later as typed or as a shortcut: only plain keys of a creation's own terminal are held (their lane takes them there, whatever is made meanwhile), so no act passes the act of a key that the person pressed before it.
    public var makerRunsNow: Bool {
        holdsCreation && !leavesPane && awaitedTab == nil && !awaitsPage && events.allSatisfy { $0.creation != nil && $0.event.modifierFlags.isDisjoint(with: [.command, .control]) }
    }

    /// Atomically removes `id` from every per-ticket map so partial cancellation leaks cannot occur.
    private func purgeTicket(_ id: Int) {
        (tabs[id], earlyTabs[id], pending[id], laneTabs[id], laneMachines[id]) = (nil, nil, nil, nil, nil)
        (madeWorkspaces[id], pressLanes[id], closingTabs[id], answering[id], newTerminals.surfaces[id]) = (nil, nil, nil, nil, nil)
        newTerminals.tickets.remove(id); newTerminals.silentStandIns.remove(id); workspaceTickets.remove(id)
        movedOnFrom.remove(id); failedWorkspaces.remove(id); strandedWorkspaces.remove(id); pressDelivered.remove(id); everyKeyCloses.remove(id)
    }

    func hasTrackedState(for ticket: Ticket) -> Bool {
        guard ticket.owner == ObjectIdentifier(self) else { return false }
        let id = ticket.id
        return tabs[id] != nil || earlyTabs[id] != nil || pending[id] != nil || laneTabs[id] != nil || laneMachines[id] != nil
            || madeWorkspaces[id] != nil || pressLanes[id] != nil || closingTabs[id] != nil || answering[id] != nil
            || newTerminals.surfaces[id] != nil || newTerminals.tickets.contains(id) || newTerminals.silentStandIns.contains(id)
            || workspaceTickets.contains(id) || movedOnFrom.contains(id) || failedWorkspaces.contains(id)
            || strandedWorkspaces.contains(id) || pressDelivered.contains(id) || everyKeyCloses.contains(id)
    }

    public func ticketPhase(_ ticket: Ticket) -> TicketPhase {
        guard ticket.owner == ObjectIdentifier(self) else { return .absent }
        let id = ticket.id
        if closingTabs[id] != nil { return .closing }
        if answering[id] != nil { return .answeringClose }
        if pending[id] != nil { return .pending }
        if strandedWorkspaces.contains(id) { return .stranded }
        if failedWorkspaces.contains(id) { return .failed }
        return hasTrackedState(for: ticket) || newTerminals.lost(id) || newTerminals.tab(id) != nil ? .resolved : .absent
    }

    /// The person closed the creation of `tab` before it existed: purge it and drop its keys. False when none pending.
    public func cancel(tab: String) -> Bool {
        let ids = Set(tabs.filter { $0.value == tab }.map(\.key))
        guard !ids.isEmpty else { return false }
        for id in ids { purgeTicket(id) }
        events.removeAll { $0.creation.map(ids.contains) ?? false }
        if pending.isEmpty, awaited.isEmpty { events.removeAll { $0.creation.flatMap { laneTabs[$0] } == nil && !isOpenClose($0.creation) && !isStranded($0.creation) } }
        return true
    }

    /// Pending closes of the focused terminal, by ticket: the closing tabs (the one focused at the Cmd-W first). A person's
    /// Cmd-W on a live terminal first waits for an answer (the close warning's daemon read), and that terminal keeps the
    /// focus meanwhile. A key typed then is the close's (its lane), never the closing terminal's: it goes where the focus
    /// is once the close ran, or to that terminal when the person cancels the close (P0 close-then-type: the first key
    /// after Cmd-W went into the closing terminal).
    private var closingTabs: [Int: [String]] = [:]

    /// Opens a pending close of tabs `closing` (the focused terminal's first, on `machine`): keys typed while the focus
    /// names one of them are its own.
    /// `takesEveryKey`: the close took its tabs out of the strip while it reads (the focus moved to a neighbour the
    /// person did not pick): every key typed in the window until it answers is the close's, whatever has the focus.
    public func openClose(closing: [String], machine: String?, takesEveryKey: Bool = false) -> Ticket {
        let creation = (newestCreation, newestOpenedAt) // the read keeps a pending creation's reply bound (review of #35275)
        let ticket = open(generation: 0)
        (newestCreation, newestOpenedAt) = creation
        closingTabs[ticket.id] = closing
        laneMachines[ticket.id] = machine
        if takesEveryKey { everyKeyCloses.insert(ticket.id) }
        return ticket
    }

    /// Closes that take every key of the window while they read (``openClose(closing:machine:takesEveryKey:)``).
    private var everyKeyCloses: Set<Int> = []

    /// Closes whose question asks the person (``parkClose(_:)``), by ticket: the tabs each closes. Their keys stay here, in
    /// typing order with every other held key of the window, until the answer names their terminal (``settleClose``).
    private var answering: [Int: [String]] = [:]

    /// Whether lane `id` is a close that still reads or asks: its keys have no terminal yet.
    private func isOpenClose(_ id: Int?) -> Bool { id.map { closingTabs[$0] != nil || answering[$0] != nil } ?? false }

    /// Whether a close of this hold still waits for its answer and closes `tab`, or takes every key of the window
    /// (a hidden close: the focus moved to a neighbour that `tab` may be).
    public func isClosing(tab: String?) -> Bool {
        everyKeyCloses.contains { closingTabs[$0] != nil } || tab.map { tab in closingTabs.values.contains { $0.contains(tab) } } == true
    }

    /// The close behind `ticket` ran, stopped or was answered: its keys are tab `tab`'s (the focused terminal's after the
    /// close), on `machine`; nil `tab` runs them as typed, in whatever has the focus then. A closing tab itself (the focus
    /// has not left it yet) gets no lane: its keys run as typed. `stays`: the person cancelled the close's question, and its
    /// keys go to the terminal it asked about (the one focused at the Cmd-W).
    /// A close that ends with no question while another close still reads or asks (two quick Cmd-Ws): its keys become that
    /// close's; a question answered Close while another close still reads: that close's. Cancel never hands them on. Every
    /// key keeps its place in the window's one typing order, whichever close answers first.
    public func settleClose(_ ticket: Ticket, keysTo tab: String?, stays: Bool = false, machine: String?) {
        guard ticket.owner == ObjectIdentifier(self) else { return }
        let answered = answering.removeValue(forKey: ticket.id)
        guard let closing = closingTabs.removeValue(forKey: ticket.id) ?? answered else { return }
        everyKeyCloses.remove(ticket.id)
        if !stays, let next = Set(closingTabs.keys).union(answered == nil ? Array(answering.keys) : []).max() {
            events = events.map { $0.creation == ticket.id ? ($0.event, next, $0.pane) : $0 }
            return resolve(ticket, awaitsFocus: false)
        }
        if stays { laneTabs[ticket.id] = closing.first } else { (laneTabs[ticket.id], laneMachines[ticket.id]) = (tab.flatMap { closing.contains($0) ? nil : $0 }, machine) }
        resolve(ticket, awaitsFocus: false)
    }

    /// The close behind `ticket` asks the person first: it waits for nothing more here, and its keys stay held, in typing
    /// order, until the answer (``settleClose(_:keysTo:stays:machine:)``). The window's keys meanwhile are the question's.
    public func parkClose(_ ticket: Ticket) {
        guard ticket.owner == ObjectIdentifier(self), let closing = closingTabs.removeValue(forKey: ticket.id) else { return }
        everyKeyCloses.remove(ticket.id)
        answering[ticket.id] = closing
        resolve(ticket, awaitsFocus: false)
    }

    /// Whether a creation of this hold still waits for its reply and shows `tab`.
    public func isCreating(tab: String) -> Bool { tabs.contains { $0.value == tab && pending[$0.key] != nil } }

    /// The pending creation whose new terminal view, tab `tab`, takes its own keys before the reply (its early view).
    public func earlyLane(tab: String) -> Int? { earlyTabs.filter { $0.value == tab }.map(\.key).max() }

    /// The lane of a key typed while the focus names (or is on its way to) tab `focusedTab`: the newest creation of
    /// this hold that shows that tab, nil when the focus names none of them (a key typed after the person moved on).
    public func lane(focusedTab: String?) -> Int? {
        if let close = everyKeyCloses.filter({ closingTabs[$0] != nil }).max() { return close }
        guard let focusedTab else { return nil }
        if let close = closingTabs.filter({ $0.value.contains(focusedTab) }).map(\.key).max() { return close }
        return laneTabs.filter { $0.value == focusedTab }.map(\.key).max()
    }

    /// `awaitsFocus`: the creation asked for focus under its generation; the keys wait until that
    /// expectation landed or was replaced. A failed creation asked for nothing.
    /// `workspace`: the workspace a new-workspace creation made (nil: it made none). A new-workspace creation that failed
    /// takes the keys typed for its terminal with it: they never go to whatever has the focus instead. So does a New
    /// Terminal Tab the daemon refused; `madeTab` names the tab of the terminal one made, `madeSurface` that terminal's id (``NewTerminalKeys``).
    public func resolve(_ ticket: Ticket, awaitsFocus: Bool, workspace: String? = nil, madeTab: (@MainActor () -> String?)? = nil, madeSurface: UInt64? = nil) {
        guard ticket.owner == ObjectIdentifier(self) else { return }
        (earlyTabs[ticket.id], tabs[ticket.id], pressLanes[ticket.id]) = (nil, nil, nil)
        guard let generation = pending.removeValue(forKey: ticket.id) else { return }
        if pending.isEmpty { repliedAt = ContinuousClock.now }
        if awaitsFocus { awaited.insert(generation) }
        let refused = newTerminals.resolve(ticket.id, landed: awaitsFocus, madeTab: madeTab, madeSurface: madeSurface) // a refused terminal tab takes its keys with it
        guard refused || workspaceTickets.contains(ticket.id) else { return }
        if awaitsFocus, let workspace {
            madeWorkspaces[ticket.id] = workspace
        } else {
            if workspaceTickets.remove(ticket.id) != nil { failedWorkspaces.insert(ticket.id) } // released at once: it keeps no later key waiting (review of #32148)
            let before = events.count
            events.removeAll { $0.creation == ticket.id } // never run into what has the focus (PersonTerminalKeyboardClaimTests)
            Self.logDropped(before - events.count, why: "its create failed")
        }
    }

    /// The workspace the newest new-workspace creation of this hold made: the window shows it before the keys go on.
    /// Nil when the hold has none, or its reply has not come (``hasPendingCreation`` holds the keys then).
    public var awaitedWorkspace: String? { workspaceTickets.max().flatMap { madeWorkspaces[$0] } }

    /// The workspace every held key waits to see shown: ``awaitedWorkspace`` unless the person left it (``personMovedOn()``).
    /// A left workspace keeps no other key waiting (review of #32148): only its own keys wait (``leftWorkspaceWithKeys``).
    public var shownWorkspaceToWaitFor: String? { workspaceTickets.subtracting(movedOnFrom).max().flatMap { madeWorkspaces[$0] } }

    /// A new workspace the person left that replied and still holds keys typed for it before they left: those keys alone
    /// wait for the window to show it with its terminal, or the hold's limit; the other lanes' keys go on (review of #32352:
    /// the store shows a new workspace a frame after the create's reply, and the keys were dropped in the reply's turn).
    public var leftWorkspaceWithKeys: (ticket: Int, workspace: String)? {
        let held = Set(events.compactMap(\.creation))
        return workspaceTickets.intersection(movedOnFrom).intersection(held).max().flatMap { id in madeWorkspaces[id].map { (id, $0) } }
    }

    /// Whether a creation of this hold, asked under the person's newest intent `generation`, keeps the window's keyboard.
    public func ownsKeyboard(generation: UInt64) -> Bool { holdsCreation && newestGeneration == generation }

    /// Whether the page the person left keeps no keys (P0 INVERSE-KEY): the focus is on its way to another tab
    /// (`awaitsOtherTab`) and a creation of this hold, asked under their newest intent `generation`, owns the keyboard.
    /// The focused tab `focusedTab` is never one this hold makes, before or after its reply (a new browser tab's own
    /// page takes the keys).
    public func keepsKeysFromLeftPage(awaitsOtherTab: Bool, generation: UInt64, focusedTab: String?) -> Bool {
        awaitsOtherTab && ownsKeyboard(generation: generation) && focusedTab.map { !madeTabs.contains($0) } != false
    }

    /// The person acted after asking for this hold's new workspaces (a click, even on the view that already had the focus,
    /// which moves no focus generation; one of their actions): the keys typed from now on are no longer those workspaces'
    /// (review of #32098: they took the new workspace's lane and were dropped when it never showed). Keys held for them
    /// before it still wait for them to show (``leftWorkspaceWithKeys``); no other key waits for them.
    public func personMovedOn() {
        guard !workspaceTickets.isEmpty else { return }
        movedOnFrom.formUnion(workspaceTickets)
        newestGeneration = nil
    }

    /// Every creation of this hold is a new workspace the person moved on from (``personMovedOn()``) or one whose create
    /// failed: a focused terminal still to show takes the keys typed now in its own lane, as with no hold (REOPEN-F4, review
    /// of #32148). A failed one alone is not enough: until the person acts, their claim keeps the keys.
    public var personLeftEveryCreation: Bool { !movedOnFrom.isEmpty && movedOnFrom.union(failedWorkspaces).count == nextID }

    /// A key typed now makes this hold wait for the focused content still to show, in its own lane (``awaitContent(_:machine:)``):
    /// the hold waits for no creation (a selection's hold, `holdUntilShown`: at launch it opens before the restored terminal's
    /// surface, and its keys, with no lane, ran into no view at its bound, hq#22681), it already waits for content (a second
    /// one gets its own lane), or the person left every creation (``personLeftEveryCreation``).
    public var mayAwaitFocusedContent: Bool { !holdsCreation || awaitedTab != nil || personLeftEveryCreation }

    /// Whether a key typed now with the focus on `focusedTab` goes on to the view at once: the person moved on from every
    /// creation of this hold (new workspaces only), the key is for no creation's or surface's terminal, and no key that
    /// runs as typed waits before it (their order).
    public func passesOn(focusedTab: String?) -> Bool {
        guard personLeftEveryCreation, !awaitsPage, lane(focusedTab: focusedTab) == nil else { return false } // a page to show keeps it
        return !events.contains { $0.creation == nil }
    }

    /// The keys held for a new workspace's terminal (no terminal lane yet) go into `tab` on `machine`: once the window
    /// shows the workspace they run in that terminal, never in what has the keyboard instead (Home's message box beside
    /// the pinned dock). With no terminal found (nil) they are dropped, as for a workspace that never showed.
    /// `paneOf`: the pane that shows a tab (nil: not known). A key that the hold keeps for a new workspace's terminal is
    /// a key of that terminal's pane, not of the pane that had the focus at its press (a pane
    /// that changes with no focus move of the person is not another place). So the tab keys' rule reads the keys that
    /// the person pressed before and after the window showed the workspace as keys of one pane
    /// (``reduceTabKeys(dropsLoneClose:kind:)``).
    public func bindNewWorkspaceKeys(to tab: String?, machine: String?, paneOf: (String) -> String? = { _ in nil }) {
        let unbound = workspaceTickets.filter { laneTabs[$0] == nil }
        guard let tab else {
            let before = events.count
            events.removeAll { $0.creation.map(unbound.contains) ?? false }
            return Self.logDropped(before - events.count, why: "its workspace shows no terminal")
        }
        for id in unbound { (laneTabs[id], laneMachines[id]) = (tab, machine) }
        guard let pane = paneOf(tab) else { return }
        events = events.map { $0.creation.map(unbound.contains) == true ? ($0.event, $0.creation, pane) : $0 }
    }

    /// Drops the held keys typed for a new workspace's terminal that the window does not show (`shown`: the workspace it
    /// shows now): still on its way, or never shown. They are never run into what has the focus instead (Home's Chief
    /// message box: dogfood v2.2.3, terminal input must never reach an agent). True when it dropped a creation's keys.
    public func dropKeys(ofWorkspacesOtherThan shown: String?) -> Bool {
        let unshown = workspaceTickets.filter { madeWorkspaces[$0] == nil || madeWorkspaces[$0] != shown }
        guard !unshown.isEmpty else { return false }
        let before = events.count
        events.removeAll { $0.creation.map(unshown.contains) ?? false }
        Self.logDropped(before - events.count, why: "the window never showed its workspace")
        workspaceTickets.subtract(unshown)
        for id in unshown { (madeWorkspaces[id], pressLanes[id]) = (nil, nil) }
        return true
    }

    private func isStranded(_ id: Int?) -> Bool { id.map { strandedWorkspaces.contains($0) || newTerminals.waitsForTab($0, standIn: laneTabs[$0] != nil) } ?? false } // or a made terminal with no tab and no stand-in that sends
    /// The hold has a key of a made New Terminal Tab with no tab in the store yet (the reply came before `tab-added`): flushed now the key has a stand-in's view to go to, or nothing, and the stand-in can be gone (the reply settled its create): the key is lost. So the hold waits for the tab, with or without a stand-in, at most its limit (``holdsForMadeTab(wake:)``). No other key makes it wait.
    public var awaitsMadeTerminal: Bool { events.contains { key in key.creation.map { newTerminals.lost($0) } ?? false } }

    public func awaits(_ generation: UInt64) -> Bool { awaited.contains(generation) }

    /// Holds `event`, typed while the focus named `focusedTab` (``lane(focusedTab:)``). A key typed for no creation's tab
    /// while a new workspace's terminal is on its way and the person has not moved on (`forNewWorkspace`) is that
    /// terminal's: its keys wait for the window to show it. An adopted lane (a cold terminal's surface hold, keys carried
    /// from another hold) is the terminal the person typed into before they asked for the workspace: it gives way to it. `pane`: the pane that has the focus at the press.
    public func capture(_ event: NSEvent, focusedTab: String?, forNewWorkspace: Bool = false, forNewestIntent: Bool = false, pane: String? = nil) {
        let workspace = forNewWorkspace ? workspaceTickets.subtracting(movedOnFrom).max() : nil // never one the person left
        let own = lane(focusedTab: focusedTab).flatMap { $0 < 0 && workspace != nil ? nil : $0 }
        let terminal = forNewestIntent ? newTerminals.ticket(newest: newestCreation, over: own) : nil // `forNewestIntent`: the person did nothing since they asked for it
        events.append((event, terminal ?? own ?? workspace, pane))
    }

    /// Whether a close key that is typed now is not held: the hold ends, and the key acts on what it closes after the held
    /// keys. A close key is not held (held, it ran later with the other keys), with one case that waits (an act
    /// never runs before the act of a key that the person pressed before it): the Close Tab key while this
    /// hold keeps a key that makes or closes a tab and that the person pressed in the same pane (`pane`: the pane that has the focus now). That key is
    /// held behind it as any other key, and the hold's end pairs it with its New Tab key (``reduceTabKeys(dropsLoneClose:kind:)``).
    /// A Close Tab key of another pane is for that pane's tab, so it is not held. `key`: whether the typed key's action is a close action, and what it does to the tabs (``TabKey``). `kind`: what a held key does to the tabs.
    /// The same pane also means this (a pane that changes with no focus move of the person is
    /// not another place): the window shows the newest new workspace of this hold that the person did not leave
    /// (`shown`: the workspace that the window shows), and the hold keeps a key that makes or closes a tab for that
    /// workspace's terminal. The hold's end gives those keys that terminal's pane (``bindNewWorkspaceKeys(to:machine:paneOf:)``).
    public func closeKeyActsNow(_ key: (closes: Bool, tabKey: TabKey?), pane: String?, shown: String? = nil, kind: (NSEvent) -> TabKey?) -> Bool {
        guard key.closes, key.tabKey == .closes else { return key.closes }
        let workspace = shown != nil && shownWorkspaceToWaitFor == shown ? workspaceTickets.subtracting(movedOnFrom).max() : nil
        return !events.contains { ($0.pane == pane || workspace != nil && $0.creation == workspace) && kind($0.event) != nil }
    }

    /// Reduces the held keys by their own meaning before an end of the hold runs them (an act
    /// never runs before the act of a key that the person pressed before it). This is the one rule for a held Close Tab
    /// key. The end that runs each held key uses it; the end of a closed window and a lane whose own view takes its keys early do not:
    /// - A Close Tab key cancels the newest New Tab key before it that the person pressed in the same pane and that is not cancelled yet, and the two go together:
    ///   the person's keys asked for no change and get none, and the close key can take no other tab. Keys of two panes make no pair.
    /// - A key of another kind was typed for the tab of the New Tab key before it. It stops the pairing: the New Tab keys
    ///   before it pair with no later Close Tab key, and those keys run in the order of the keys.
    /// - `dropsLoneClose` (a forced end: at the reply bound the held keys run at the thing that has the focus then; at the limit and when the focus left, each for its own terminal): a Close Tab key with no
    ///   New Tab key that it can cancel goes too. It is a lost key, and it never closes a tab that was there before the
    ///   keys.
    /// `kind`: what a held key does to the tabs. Returns how many pairs went and how many lone Close Tab keys were lost.
    public func reduceTabKeys(dropsLoneClose: Bool, kind: (NSEvent) -> TabKey?) -> (pairs: Int, lost: Int) {
        var open: [String?: [Int]] = [:], gone: Set<Int> = [], pairs = 0, lost = 0 // the New Tab keys that a Close Tab key can cancel, by the pane of their press
        for (index, key) in events.enumerated() {
            switch kind(key.event) {
            case .makes?: open[key.pane, default: []].append(index)
            case .closes?:
                if let made = open[key.pane]?.popLast() { gone.formUnion([made, index]); pairs += 1 } else if dropsLoneClose { gone.insert(index); lost += 1 }
            case nil: open.removeAll()
            }
        }
        if !gone.isEmpty { events = events.enumerated().filter { !gone.contains($0.offset) }.map(\.element) }
        return (pairs, lost)
    }

    /// Holds `earlier` (keys taken and not run yet, typed after the key that started the newest creation) before the
    /// keys held now. Each keeps the terminal it was typed for, also when it came from another hold: only the keys of
    /// `issuer`'s lane (the lane of the key that started the creation; nil: no lane) move to the new creation, as the
    /// person typed them after that lane's Cmd-D (P0 1193 follow-up: a key held for another terminal went to the split).
    public func prepend(_ earlier: [(event: NSEvent, lane: HeldLane?, pane: String?)], issuer: HeldLane?) {
        let creation = nextID > 0 ? nextID : nil
        let entries = earlier.map { key in (event: key.event, creation: key.lane == issuer ? creation : key.lane.map(adopt), pane: key.pane) }
        events.insert(contentsOf: entries, at: 0)
    }

    /// The lane of this hold that delivers to `lane`'s terminal: one of its creations that shows that tab, else a lane
    /// it keeps only for keys carried over from another hold (a negative number, never a pending creation).
    private func adopt(_ lane: HeldLane) -> Int {
        if let id = laneTabs.first(where: { $0.value == lane.tab })?.key { return id }
        adopted += 1
        let id = -adopted
        laneTabs[id] = lane.tab
        (laneMachines[id], newTerminals.surfaces[id]) = (lane.machine, lane.madeSurface) // a made terminal's id goes with its keys
        return id
    }

    /// The focused terminal this hold waits to show (``awaitSurface(of:)``); nil for a creation's hold.
    public private(set) var awaitedTab: String?

    /// The hold waits for the surface of `lane`'s terminal, which the focus names before it shows (a reopened
    /// window, a workspace shown cold): keys typed while the focus names it are its own, and go to that terminal
    /// at the hold's end even when its view never came (by the daemon), never to another one (REOPEN-F4).
    public func awaitSurface(of lane: HeldLane) {
        awaitedTab = lane.tab
        awaitsPage = false
        _ = adopt(lane)
    }

    /// The hold waits for a focused page whose content is not made yet (a restored Chromium tab): every key but a close
    /// waits, with no terminal lane, and runs again as typed once it shows (REOPEN-F4 browser case).
    public private(set) var awaitsPage = false

    /// The hold waits for `content` (``AwaitedContent``): a terminal by its lane on `machine`, a page with no lane.
    public func awaitContent(_ content: AwaitedContent, machine: String?) {
        guard content.hasTerminalLane else { (awaitedTab, awaitsPage) = (content.tab, true); return }
        awaitSurface(of: HeldLane(tab: content.tab, machine: machine))
    }

    /// Whether the newest creation of this hold waited `bound` or longer for its reply: its keys go on (cmux-ad m12).
    public func waitedPastReplyBound(_ bound: Duration? = nil) -> Bool {
        awaitsCreationReply && ContinuousClock.now - (newestOpenedAt ?? began) >= (bound ?? replyWaitLimit)
    }

    /// A creation (never a close's read, which has its own deadline) waits for its reply.
    var awaitsCreationReply: Bool { pending.keys.contains { closingTabs[$0] == nil } }

    /// The newest creation's reply keeps the keys at most ``replyWaitLimit``: then ``onBound`` with ``Bound/reply``.
    private func armReplyBound() {
        let (opened, bound) = (newestCreation, replyWaitLimit)
        // task-owner: one-shot bound on this hold's reply wait; a hold that ended or opened a newer creation makes it a no-op.
        // Detached: the held keys run again in a turn of their own, never under the opening run's task locals (review of #35874); high: the person's held keys wait for it.
        Task.detached(priority: .high) { [weak self] in
            try? await Task.sleep(for: bound) // wakeup-allow: one-shot bound on a key hold whose creation's reply never comes
            await self?.replyBoundPassed(opened: opened)
        }
    }

    /// The reply bound passed: no creation waits for its reply any more. A new workspace's keys go into the terminal the
    /// person typed into at the press (``pressLanes``) only if the person made no focus choice since (`personMoves`, the
    /// focus machine's ``FocusState/personMoveSeq``, is the count of the press; no script's move counts) and the window still
    /// shows that terminal (`shows`: the selected tab of its pane in the shown workspace). Else they are counted and logged,
    /// never typed (lead on #35275). Another creation's keys run as typed in what has the keyboard; a close keeps its lane.
    public func endReplyWait(personMoves: UInt64?, shows: (String) -> Bool) {
        let waiting = Set(pending.keys).subtracting(closingTabs.keys)
        for id in waiting {
            (pending[id], tabs[id], earlyTabs[id]) = (nil, nil, nil)
            newTerminals.tickets.remove(id); newTerminals.silentStandIns.remove(id)
            let press = pressLanes.removeValue(forKey: id)
            if !workspaceTickets.contains(id) {
                (laneTabs[id], laneMachines[id]) = (nil, nil) // run as typed in what has the keyboard (its provisional view)
            } else if let press, press.personMoves == personMoves, shows(press.lane.tab) {
                (laneTabs[id], laneMachines[id]) = (press.lane.tab, press.lane.machine) // the person did not move: the press terminal
                pressDelivered.insert(id)
            } else {
                strandedWorkspaces.insert(id) // the person moved on, or no terminal: never typed into anything
            }
        }
        workspaceTickets.subtract(waiting)
        if !waiting.isEmpty, pending.isEmpty { repliedAt = ContinuousClock.now }
    }

    /// Whether `ticket` is one of this hold's.
    public func owns(_ ticket: Ticket) -> Bool { ticket.owner == ObjectIdentifier(self) }

    /// The terminal lane `id` delivers to; nil for no lane.
    private func heldLane(_ id: Int?) -> HeldLane? { id.flatMap { id in (newTerminals.tab(id) ?? laneTabs[id]).map { HeldLane(tab: $0, machine: laneMachines[id], madeSurface: newTerminals.surfaces[id]) } } }

    public func take() -> [NSEvent] { // stranded keys go only into a terminal (``take(focused:keeping:isShortcut:)``)
        defer { events.removeAll(); endMadeTabWatch() }
        return events.filter { !isStranded($0.creation) }.map(\.event)
    }

    /// Takes the keys of lane `lane` only, in typing order, to run again as typed (its early view has the keyboard);
    /// the others keep waiting.
    public func take(lane: Int) -> [HeldKey] {
        defer { events.removeAll { $0.creation == lane } }
        return events.filter { $0.creation == lane }.map { .run($0.event, lane: heldLane(lane), pane: $0.pane) }
    }

    /// Ends the hold: every held key in typing order, each for its own terminal while the focus is on tab `focused`.
    /// `isShortcut(event, tab)`: whether `event` runs an app shortcut in tab `tab`'s context.
    /// `keeping`: a creation whose keys stay held (a left workspace still to show, ``leftWorkspaceWithKeys``).
    public func take(focused: String?, keeping kept: Int? = nil, isShortcut: (NSEvent, String) -> Bool) -> [HeldKey] {
        var keys: [HeldKey] = []
        for (event, id, pane) in events where kept == nil || id != kept {
            if isStranded(id) { untypedTerminalKeys += 1; continue } // the person moved on, or no terminal: counted, never typed
            guard let lane = heldLane(id), lane.tab != focused || id.map(pressDelivered.contains) == true else { // a run goes to the KEY window
                keys.append(.run(event, lane: heldLane(id), pane: pane))
                continue
            }
            if !event.modifierFlags.isDisjoint(with: [.command, .control]), isShortcut(event, lane.tab) {
                keys.append(.command(event, lane: lane, pane: pane))
            } else if case .type(let earlier, let last, let panes)? = keys.last, last == lane {
                keys[keys.count - 1] = .type(earlier + [event], lane: lane, panes: panes + [pane])
            } else {
                keys.append(.type([event], lane: lane, panes: [pane]))
            }
        }
        events.removeAll { kept == nil || $0.creation != kept }; endMadeTabWatch() // no key of a made terminal waits for its tab any more
        return keys
    }
}
