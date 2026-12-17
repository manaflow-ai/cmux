#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileLinkFFI
import SwiftUI
import UIKit

/// The tab or workspace on screen closes on the Mac (T50, Aziz 2026-12-05: "when a tab I'm using or
/// workspace I'm using closes while I'm using it on the iOS app, handle it gracefully in the UX").
///
/// A close the Mac said (`AppStore.noteClosed`, from its close events) lands at once:
/// - the tab on screen closed: the page moves to the tab the Mac's own close lands on (its
///   `close_focus` rule in Rust: the next tab of its pane, else the one before, else the
///   workspace's neighbour), and the top toast says what closed and where, once;
/// - the workspace closed, or its last tab with it: the screen goes back to Workspaces (the row
///   leaves the list after the page has gone) and the list says so.
/// What the person typed there and did not send is never dropped: the notice keeps it, with Copy
/// Text, until they copy it or dismiss it. A tab or workspace only missing from a list (a
/// reconnect, a Mac asleep) is not a close: it is held (`holdSelectedTab`), and let go with a
/// notice only once a linked Mac has left it out past the grace.
extension WorkspaceTabsSource {
    /// False: the screen is leaving (or keeps what it shows while its workspace is missing), and
    /// the list must not change under it (an empty list makes the kit open a new tab on the Mac).
    func landIfClosed(_ published: Workspace?, linked: Bool) -> Bool {
        if leavingClosed { return false }
        // Before the screen appeared nobody was using it: a tab closed before then is just not
        // listed (the screen opens on a listed one), and `init` must not write (it runs in a view update).
        guard hasAppearedOnScreen else { return true }
        guard let shown = workspaceSnapshot ?? published else { return true }
        let macID = shown.macID
        noteWhyTabClosed(macID: macID)
        // (A workspace this phone created goes by the Mac's id once it has one.)
        if let cause = store.closedWorkspace(store.resolvedWorkspaceID(workspaceID), macID: macID) {
            if closedHere(shown) {
                // This phone closed its last tab, and the Mac the workspace with it: nothing to say.
                closedLog(selectedTabID ?? "-", landing: nil)
                exitOnce()
            } else {
                leave(.workspace, title: shown.title, reason: .closed(cause), shown: shown)
            }
            return false
        }
        guard let published else {
            // Missing, not said closed: what shows stays (no blank page), and goes once a linked
            // Mac has left it out past the reconnect grace.
            waitOutMissingWorkspace(shown, linked: linked)
            return false
        }
        missingWorkspaceTask?.cancel()
        missingWorkspaceTask = nil
        // Emptied on a linked Mac, its last tab gone past the hold with no close said (an older Mac
        // that keeps the workspace): back to Workspaces. An empty list here would have the kit
        // open a new tab on the Mac, as Safari does when its last tab closes, which nobody asked.
        if published.tabs.isEmpty, linked, heldGraceDone, let held = heldTab {
            heldTab = nil
            leave(notice: CloseNotice(subject: .tab, title: held.tab.title, macName: macName, reason: .gone,
                                      draft: tabGone(held.tab.id, kind: held.tab.kind, macID: macID),
                                      macID: macID, subjectID: held.tab.id), shown: shown)
            return false
        }
        guard let id = selectedTabID, id != Self.screenSharingTabID, !removedHere.contains(id), !closingHere.contains(id),
              !published.tabs.contains(where: { $0.id == id }),
              let cause = store.closedTab(id, macID: macID), !listedElsewhere(id, macID: macID) else { return true }
        let closed = shown.tabs.first { $0.id == id } ?? heldTab?.tab
        let next = Self.closeLanding(closed: id, before: shown, after: published)
        let draft = tabGone(id, kind: closed?.kind, macID: macID)
        // A question about the closed tab has nothing left to ask about.
        if renamingTab?.id == id { renamingTab = nil }
        let notice = CloseNotice(subject: .tab, title: closed?.title ?? "", macName: macName, reason: .closed(cause), draft: draft,
                                 macID: macID, subjectID: id)
        heldTab = nil
        guard let next else {
            // Nothing of the workspace is left here (its last tab, on a Mac that keeps the empty
            // workspace): back to Workspaces, where the notice shows.
            leave(notice: notice, shown: shown)
            return false
        }
        closedLog(id, landing: next)
        land(on: next)
        show(notice)
        return true
    }

    /// The tab the Mac's own close lands on (`closeLandingTab`, Rust): the next tab of the closed
    /// tab's pane, else the one before it, else the workspace's neighbour; nil when none is left.
    static func closeLanding(closed: String, before: Workspace, after: Workspace) -> String? {
        closeLandingTab(closed: closed, before: places(before), after: places(after))
    }

    private static func places(_ workspace: Workspace) -> [ClosedTabPlace] {
        var panes: [String: String] = [:]
        for screen in workspace.layout?.screens ?? [] {
            for pane in screen.panes { for tab in pane.tabIDs { panes[tab] = String(pane.id) } }
        }
        return workspace.tabs.map { ClosedTabPlace(id: $0.id, pane: panes[$0.id]) }
    }

    /// Every tab the screen shows is one this phone is closing or closed itself (its last tab's
    /// close took the workspace with it on the Mac): the close is the person's own.
    private func closedHere(_ shown: Workspace) -> Bool {
        guard !closingHere.isEmpty || !removedHere.isEmpty else { return false }
        return shown.tabs.allSatisfy { closingHere.contains($0.id) || removedHere.contains($0.id) }
    }

    /// A terminal closes on exit with its close said first and its program's end after (the
    /// Mac's own terminals): the line already up says why now, in place, instead of a second one.
    private func noteWhyTabClosed(macID: String) {
        guard let notice = closeNotice, notice.subject == .tab, notice.reason == .closed(.closed),
              let tab = notice.subjectID, store.closedTab(tab, macID: macID) == .processExited else { return }
        closeNotice?.reason = .closed(.processExited)
    }

    /// The screen goes back to Workspaces, once: a close, the person's own last tab going and a
    /// missing workspace can each ask in the same moment, and a second dismiss would pop the
    /// screen under this one.
    func exitOnce() {
        guard !leavingClosed else { return }
        leavingClosed = true
        missingWorkspaceTask?.cancel()
        missingWorkspaceTask = nil
        exit()
    }

    /// The person's own way back (Back, All Workspaces, Reveal): it leaves, unless a close is
    /// already taking the screen back (`exitOnce`), and never latches. A Back the system did not
    /// carry out (a pop it declined mid-transition) can be pressed again, and each Back leaves.
    func exitAsked() {
        guard !leavingClosed else { return }
        exit()
    }

    /// A tab id the Mac lists in another of its workspaces moved there; it did not close.
    private func listedElsewhere(_ id: String, macID: String) -> Bool {
        let own = store.resolvedWorkspaceID(workspaceID)
        return store.workspaces.contains { $0.macID == macID && $0.id != own && $0.tabStubs.contains { $0.id == id } }
    }

    /// The page moves to `id` the way every tab this screen opens from code does (Go to Tab, a
    /// link, a tab closed here): the kit's own strip slides its chip to it (Reduce Motion: no
    /// slide), and the page is the landed tab's own live page from its first frame. Not inside an
    /// outer animation: on a real Mac, a page landing on the next tab of the closed tab's pane
    /// under `withAnimation` stayed black (its live page never drew) until another tab opened.
    private func land(on id: String) {
        // The closed page's keyboard goes with it; the page landed on raises none of its own.
        dismissKeyboard()
        selectedTabID = id
        store.noteOpened(tabID: id, in: workspaceID)
        // VoiceOver reads the page now on screen (the notice is announced as it shows).
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    /// A closed tab's page goes with what it held: its terminal's host (attach, size claim,
    /// reattach), its chat surface, its browser models. Returns its unsent text.
    private func tabGone(_ id: String, kind: WorkspaceTab.Kind?, macID: String) -> String? {
        var draft = terminal.unsentText(for: id)
        // Outside this rebuild: the page leaving may still read its host this frame.
        Task { @MainActor [weak self] in self?.terminal.tabClosed(id) }
        if draft == nil, let surface = surfaces[id], !surface.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = surface.text
        }
        let key = ComposerDraftStore.key(macID: macID, tabID: id)
        if draft == nil, kind == .agent, let kept = drafts?.text(for: key),
           !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = kept
        }
        // The notice holds it now; the tab's id never comes back.
        drafts?.clear(key)
        surfaces[id] = nil
        browsers[id] = nil
        streamed.drop(tab: id)
        native.drop(tab: id, macID: macID)
        if kind == .agent || kind == nil { dropCardPicture(id, macID: macID) }
        return draft
    }

    /// The workspace closed (or what is left of it is nothing): its sheets close unanswered, its
    /// pages let go, and the screen goes back to Workspaces, which says what closed.
    private func leave(_ subject: CloseNotice.Subject, title: String, reason: CloseNotice.Reason, shown: Workspace) {
        let draft = selectedTabID.flatMap { id in tabGone(id, kind: shown.tabs.first { $0.id == id }?.kind, macID: shown.macID) }
        leave(notice: CloseNotice(subject: subject, title: title, macName: macName, reason: reason, draft: draft,
                                  macID: shown.macID, subjectID: store.resolvedWorkspaceID(workspaceID)), shown: shown)
    }

    private func leave(notice: CloseNotice, shown: Workspace) {
        guard !leavingClosed else { return }
        // Under a page pushed over it (Screens, Panes, a group's page) this screen already said it
        // went (`screenDisappeared`): the list releases the held row once it is the screen.
        closeCovers()
        dismissKeyboard()
        let others = shown.tabs.map(\.id).filter { $0 != selectedTabID }
        Task { @MainActor [weak self] in for id in others { self?.terminal.tabClosed(id) } }
        closedLog(selectedTabID ?? "-", landing: nil)
        // A tab that closed a moment before (its notice still up here, or on Workspaces) keeps
        // its unsent text: one slot, and nothing typed is dropped from it.
        store.closeNotice = notice.replacing(closeNotice).replacing(store.closeNotice)
        closeNotice = nil
        closeNoticeClock?.cancel()
        exitOnce()
    }

    private func waitOutMissingWorkspace(_ shown: Workspace, linked: Bool) {
        guard linked else {
            missingWorkspaceTask?.cancel()
            missingWorkspaceTask = nil
            return
        }
        guard missingWorkspaceTask == nil else { return }
        let clock = clock
        missingWorkspaceTask = Task { @MainActor [weak self] in
            do { try await clock.sleep(for: Self.reconnectGrace) } catch { return }
            guard let self, !Task.isCancelled, !self.leavingClosed, self.store.workspace(id: self.workspaceID) == nil,
                  self.linkUp(shown.macID) else { return }
            // A workspace this phone was still creating that went says so itself.
            if shown.tabs.contains(where: \.isProvisional) { return self.exitOnce() }
            self.leave(.workspace, title: shown.title, reason: .gone, shown: shown)
        }
    }

    private func linkUp(_ macID: String) -> Bool {
        store.macConnection[macID].map { $0 == .connected } ?? true
    }

    /// The selected tab, held past the grace by a linked Mac that never said it closed
    /// (`holdSelectedTab`): its page went to its neighbour, and this says so.
    func heldTabGone(_ tab: WorkspaceTab) {
        // Moved to another workspace on the Mac: not gone, and nothing to say here.
        guard let macID = workspaceSnapshot?.macID, !listedElsewhere(tab.id, macID: macID) else { return }
        let draft = tabGone(tab.id, kind: tab.kind, macID: macID)
        show(CloseNotice(subject: .tab, title: tab.title, macName: macName, reason: .gone, draft: draft,
                         macID: macID, subjectID: tab.id))
    }

    /// The notice over the page (the workspace's toast). One slot: a newer close takes it, with
    /// the older one's unsent text.
    func show(_ notice: CloseNotice) {
        closeNotice = notice.replacing(closeNotice)
        armCloseNoticeClock()
    }

    /// A notice with nothing to keep goes after its lifetime, counted while it can be read: the
    /// clock stops in the background and when the screen goes, and starts over when it is back
    /// (`sceneActiveChanged`, `opened`). One that holds unsent text has no clock.
    func armCloseNoticeClock() {
        closeNoticeClock?.cancel()
        closeNoticeClock = nil
        guard sceneActive, !leavingClosed, !closeNoticeYields, let notice = closeNotice, let lifetime = notice.lifetime else { return }
        // The sources clock, not the wall: a test advances it, and an overloaded simulators real
        // seconds would let a notice go before the test reads it (ClosedUnderYouTests, job 152758503617).
        let clock = clock
        closeNoticeClock = Task { @MainActor [weak self] in
            do { try await clock.sleep(for: lifetime) } catch { return }
            guard let self, self.closeNotice?.id == notice.id else { return }
            withAnimation(CmuxMobileTheme.standard.motion.smooth.animation.unlessReduceMotion) { self.closeNotice = nil }
        }
    }

    /// The list read the link again (`refreshTabs`): a notice waiting under the connection's line
    /// has no clock, and gets one when its Mac is back; one that can be read keeps its own.
    func syncCloseNoticeClock() {
        guard closeNotice != nil else { return }
        if closeNoticeYields {
            closeNoticeClock?.cancel()
            closeNoticeClock = nil
        } else if closeNoticeClock == nil {
            armCloseNoticeClock()
        }
    }

    /// While the Mac it closed on is not linked, the connection's own line comes first over the
    /// page (the notice waits under it): a notice never hides that the Mac went away.
    var closeNoticeYields: Bool {
        guard let mac = closeNotice?.macID else { return false }
        return !linkUp(mac)
    }

    /// The notice as the page's top toast (``PageNotice``): Copy Text when it holds a draft; a
    /// dismissal clears it.
    var closeNoticePage: PageNotice? {
        guard let notice = closeNotice else { return nil }
        return PageNotice(notice.bannerState, action: notice.draft == nil ? nil : { [weak self] in self?.copyCloseNoticeDraft() },
                          dismiss: { [weak self] in self?.closeNotice = nil })
    }

    /// Copy Text: the unsent text to the pasteboard, and the notice goes.
    func copyCloseNoticeDraft() {
        guard let notice = closeNotice, notice.draft != nil else { return }
        notice.copyDraft()
        withAnimation(CmuxMobileTheme.standard.motion.smooth.animation.unlessReduceMotion) { closeNotice = nil }
    }

    /// The screen left: a closed workspace's held row goes from the list now that the list
    /// shows (after the pop, so the person sees it go; at once in the background).
    func closedScreenGone() {
        closeNoticeClock?.cancel()
        closeNoticeClock = nil
        // A page pushed over this one (Screens, Panes, a group's page) leaves the workspace on screen.
        guard route == nil || leavingClosed else { return }
        let id = store.resolvedWorkspaceID(workspaceID)
        if store.workspaceOnScreen == id { store.workspaceOnScreen = nil }
        guard store.heldClosedRows.contains(id) else { return }
        let macID = workspaceSnapshot?.macID
        guard sceneActive else { return store.releaseClosedRow(id, macID: macID) }
        Task { @MainActor [store] in
            try? await Task.sleep(for: .milliseconds(450))
            withAnimation(CmuxMobileTheme.standard.motion.smooth.animation.unlessReduceMotion) { store.releaseClosedRow(id, macID: macID) }
        }
    }

    private func closedLog(_ id: String, landing: String?) {
        tabsLog.notice("closed on the Mac: \(id, privacy: .public) in \(self.workspaceID, privacy: .public); lands on \(landing ?? "Workspaces", privacy: .public)")
    }
}

extension CloseNotice {
    /// The notice in the connection banner's look (the screen's one top toast): its line, the
    /// draft's line under it, and Copy Text.
    public var bannerState: ConnectionBannerState {
        var state = ConnectionBannerState.page(text, symbol: symbol, id: "closed.notice",
                                               action: actionTitle.map { (title: Optional($0), id: "closed.notice.copy") })
        state.detail = detail
        return state.identified(id.uuidString)
    }

    /// Copy Text: the unsent text to the pasteboard.
    @MainActor public func copyDraft() {
        guard let draft else { return }
        UIPasteboard.general.string = draft
        CmuxMobileTheme.standard.haptics.success()
    }
}
#endif
