import AppKit
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings
import Observation

extension NotificationCenterService {
    /// What a viewed tab's arrivals need, pushed by observation of the viewed
    /// tabs, no poll and no settle re-run:
    /// - a `done` or `error` record that arrives while the user looks at its
    ///   tab (key window, cmux active) is seen at once;
    /// - an unread notification on a viewed tab is read at once, on every
    ///   path that marks it unread (an arrival, a held delivery, a resync),
    ///   when the dismissal policy reads on focus (`interacted(.focus)`, the
    ///   default; `click` keeps it until the pane is clicked or typed in).
    /// Focus, typing, clicks and opens see the rest through `interacted`. An
    /// agent chat's turns are acpmux's (`unread`, cx-n8ou): its pane says
    /// whether it shows the chat.
    func followViewedProgramStatus(_ store: DaemonStore) -> Task<Void, Never> {
        Task { [weak self] in // task-owner: start(services:) keeps the handle in tasks
            for await _ in ObservationStream({ [weak self] in self?.viewedFacts(store) ?? ViewedTabsFacts(revision: 0, tabs: []) }) {
                guard let self else { return }
                // A tab a strip press is moving is focused, not looked at (`viewHolds`).
                let all = self.viewedTabs(store)
                let viewed = self.unheld(all)
                let heldKeys = Set(all.filter { self.viewHolds.contains($0.id) }.map { self.highlightKey(for: $0) })
                for tab in viewed { self.interacted(.focus, tab: tab) }
                self.clearTabMarks(entering: viewed, heldKeys: heldKeys)
            }
        }
    }

    /// Clears the manual mark (``TabUnreadMark``) of each tab that came into view from a
    /// different tab when dismissal clears on focus (``ViewedTabMarks`` preserves keys across
    /// transient focus loss and held drags).
    func clearTabMarks(entering viewed: [TabModel], heldKeys: Set<HighlightKey> = []) {
        let entered = viewedTabMarks.advance(viewed: viewed.map { highlightKey(for: $0) }, held: heldKeys)
        guard !entered.isEmpty, preferences.dismissal == .focus else { return }
        for tab in viewed where tab.markedUnread && entered.contains(highlightKey(for: tab)) {
            guard let daemon = owner(of: tab) else { continue }
            if DesignSettings.shared.attention.flashesOnEntry(.focus) { entryReads.insert(tab.id) }
            try? TabUnreadMark.set(false, tab: tab, daemon: daemon)
        }
    }

    /// Compatibility overload for callers passing bare tab ids as `held`.
    func clearTabMarks(entering viewed: [TabModel], held: Set<String>) {
        let localSession = services?.daemon.identity?.session
        let heldKeys = Set(held.map { id in
            services?.daemon.store.tab(id: id).map { highlightKey(for: $0) }
                ?? HighlightKey(machine: MachineRegistry.localID, session: localSession, id: id)
        })
        clearTabMarks(entering: viewed, heldKeys: heldKeys)
    }

    /// Records `tab` as already attended when marked unread while shown in the active window's
    /// focused pane (including behind a transient overlay or right after launch).
    func noteMarkedWhileViewed(_ tab: TabModel, in pane: PaneModel, on daemon: DaemonService) {
        let active = services?.windows.active
        let isFocused = active?.content?.daemon === daemon && active?.focusedPane?.pane === pane
            && active?.focusedPane?.stripModel.selectedID?.rawValue == tab.id
        if isViewed(tab) || isFocused { viewedTabMarks.noteViewed(highlightKey(for: tab)) }
    }

    /// What the rules follow: which tabs are viewed (`viewedRevision`, bumped
    /// when a window's settled focus changes), their OSC 7501 records and
    /// whether they hold an unread notification.
    func viewedFacts(_ store: DaemonStore) -> ViewedTabsFacts {
        ViewedTabsFacts(revision: viewedRevision,
                        tabs: viewedTabs(store).map { ViewedProgramStatus(tab: $0.id, records: $0.programStatus, unread: $0.hasUnread, attention: $0.attention.map { "\($0.atMs) \($0.requestID ?? "")" }) })
    }

    /// The tabs shown in a key window while cmux is active: each window's
    /// focused tab, found in its own pane (O(1) per window), in the window's own
    /// daemon store (any machine; `store` is unused).
    func viewedTabs(_ store: DaemonStore) -> [TabModel] {
        guard let services, services.appActiveSource() else { return [] }
        return services.windows.controllers.compactMap { controller in
            guard ownsKey(controller), let resolved = Self.shownFocus(controller), let id = viewedTab(controller),
                  let pane = resolved.pane, let content = controller.content, let model = content.paneModel(key: pane),
                  content.daemon.store.pane(model.handle) === model else { return nil }
            return model.tabs.first { $0.id == id }
        }
    }
}
