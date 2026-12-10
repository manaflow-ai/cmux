import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFocus
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWindowRules

/// The one question a user's tab close can ask (#17501, as classic #17430).
/// A closed terminal ends after the daemon's reap grace, so a close asks
/// only while a closing terminal is doing work: an agent at work in it
/// ("Claude is still working.", `app.warnBeforeClosingAgentSession`), else a
/// foreground program (`app.warnBeforeClosingTab`), not a background task's viewer. Idle terminals, browser
/// tabs, New Tab pages and agent chats (their session keeps running in
/// acpmux) close at once, and the undo toast brings them back. Automation
/// never asks.
@MainActor
enum TabCloseGuard {
    /// Runs `close` at once, or after the person confirms the question.
    /// `close` gets what the question asked the terminals, so the close's undo
    /// toast decision does not ask them again (one daemon read per Cmd-W, not two).
    /// `parts`: the panes the tabs leave. When each keeps a tab or can show itself leaving (`showPaneClose`), the tabs (and a pane
    /// they empty) leave in this turn, terminals alive (`HiddenTabClose`); `close` gets that hide to lift as it closes (no flash).
    static func close(_ tabs: [TabModel], on daemon: DaemonService, services: AppServices, window: NSWindow?,
                      leaving parts: [(pane: PaneController, ids: [StripTabID])] = [], keeping: (pane: PaneController, id: StripTabID)? = nil,
                      close: @escaping @MainActor (_ asked: RunningPrograms, _ hidden: HiddenTabClose?) -> Void) {
        guard CloseUndoToasts.isUserClose, window != nil, let (warnings, closeReads) = reads(tabs, services: services) else { return close([:], nil) }
        // A second close of tabs this close is already asking about (a double click on a close button) is the same close.
        guard tabs.contains(where: { !asking.contains($0.id) }) else { return }
        let ids = Set(tabs.map(\.id))
        asking.formUnion(ids)
        let known = closeReads.knownToAsk(tabs, warnings); if !known { reading.formUnion(ids) } // known: its tab stays, a next Cmd-W closes nothing
        // The tabs leave now, their terminals alive: only the daemon's read below ends a process (SL-3; lead, #31875).
        // A page that decides its own close (beforeunload) is never hidden: it runs its decision after the read, in place.
        let decides = services.closedTabs?.undoToasts.pageDecidesClose ?? CloseUndoToasts.livePageDecidesClose
        // An emptied pane hides only if its layout shows it leaving (never the screen's last) and holds no page (asking starts its close).
        let emptied = parts.map { part in empties(part.pane, closing: part.ids) }
        let hides = !parts.isEmpty && !known && zip(parts, emptied).allSatisfy { part, emptied in part.pane.daemon === daemon
            && (!emptied || (part.pane.workspace?.layoutModel.canShowPaneClose(part.pane.layoutPaneID) == true && !part.ids.contains { part.pane.tab($0)?.kind == .browser }))
            && !part.ids.contains { decides(part.pane, $0) } }
        // Keys typed during the read are the close's, never the closing terminal's; a question parks them for its answer.
        // Opened while the closing tab still has the focus; with the hide, every key of the window is the close's.
        let coordinator = services.keyRouter.creationInputCoordinator, keys = coordinator.beginClose(of: tabs, in: window, hides: hides)
        // Rolled back, an emptied pane comes back with its focus (any tab back shows a pane a later close hid: #32898); lifted, its hold is handed off to the proceeding close without restoring the pane or double-committing.
        let hidden = !hides ? nil : HiddenTabClose.hide(parts.flatMap { part in part.ids.compactMap { part.pane.tab($0)?.surface } }, in: daemon.store,
                                                        panes: zip(parts, emptied).map { part, emptied in
            let pane = part.pane, selected = pane.stripModel.selectedID, focused = pane.isFocusedInWorkspace
            return { @MainActor restored in
                pane.apply(pane.snapshot()); if !restored, let keeping, keeping.pane === pane, pane.stripModel.tab(keeping.id) != nil { pane.select(keeping.id) } // the kept tab shows in this turn (cmux-ad i7)
                if emptied, !restored { _ = pane.showPaneClose() }
                if restored, !pane.stripModel.tabs.isEmpty, let workspace = pane.workspace, workspace.layoutModel.withdrawPaneClose(pane.layoutPaneID) {
                    workspace.applyCurrent()
                    if focused { workspace.layoutModel.focus(pane.layoutPaneID, notify: false); PaneHandlers.focus(pane.layoutPaneID, in: workspace) }
                }
                if restored, let selected { pane.applySelection(selected) }
            }
        }, lifted: zip(parts, emptied).filter { $0.1 }.map { part in { @MainActor in part.0.pane.workspace?.layoutModel.handOffPaneClose(part.0.pane.layoutPaneID) } })
        Task { @MainActor in
            let (prompt, asked) = await promptAndAnswers(closing: tabs, on: daemon, services: services, confirmed: true) // no answer asks
            reading.subtract(ids)
            guard let prompt else {
                asking.subtract(ids)
                close(asked, hidden)
                return coordinator.endClose(keys, in: window)
            }
            // A program runs: its tab comes back in place, selected, before the question.
            hidden?.restore()
            let parked = coordinator.parkClose(keys, in: window)
            DestructiveConfirmation.present(prompt, in: window, settings: services.settings) {
                asking.subtract(ids)
                if $0 { close(asked, nil) }
                coordinator.endClose(nil, parked: parked, stays: !$0, in: window)
            }
        }
    }

    /// The tabs whose close is still asking (the daemon's read, then the question): they
    /// stay in their strip, selected, until it answers; a second close of them is the same close.
    private(set) static var asking: Set<String> = []
    /// Those still in the daemon's read: a quick next Cmd-W skips them. Once the question
    /// shows, a Cmd-W behind it closes nothing until the person answers.
    private(set) static var reading: Set<String> = []

    /// ``TabStripModel/cmdWTarget(_:closing:skipped:)`` for `pane`: its tabs still in the daemon's read, or whose page
    /// decides its close (``PageClosingTabs``), are closing; tabs whose question shows are never the next one.
    static func cmdWTarget(_ id: StripTabID, in pane: PaneController) -> StripTabID? {
        let pages = pane.services.closedTabs?.undoToasts.pageClosing
        return pane.stripModel.cmdWTarget(id, closing: { reading.contains($0.rawValue) || pages?.contains($0.rawValue) == true },
                                          skipped: { asking.contains($0.rawValue) })
    }

    /// A Close Tab press as ``PaneCloseAim`` reads it: the input event AppKit is dispatching (its
    /// time and repeat flag), else the time of the press that started a gated run, else now.
    static func press(_ ctx: AppActionContext, _ invocation: ActionInvocation) -> PaneCloseAim.Press {
        let event = ctx.registry.dispatchingInputEvent()
        switch event?.type {
        case .keyDown?:
            return .init(time: event?.timestamp ?? 0, isKey: true, isRepeat: event?.isARepeat == true)
        case .leftMouseDown?, .leftMouseUp?, .rightMouseDown?, .rightMouseUp?, .otherMouseDown?, .otherMouseUp?, .keyUp?:
            return .init(time: event?.timestamp ?? 0, isKey: false, isRepeat: false)
        default:
            return .init(time: invocation.inputTimestamp ?? ProcessInfo.processInfo.systemUptime, isKey: false, isRepeat: false)
        }
    }

    /// Whether closing `closing` leaves `pane` with no tab (tabs whose close is still asking count as closed).
    static func empties(_ pane: PaneController, closing: [StripTabID]) -> Bool {
        let pages = pane.services.closedTabs?.undoToasts.pageClosing
        return pane.orderedIDs.allSatisfy { closing.contains($0) || asking.contains($0.rawValue) || pages?.contains($0.rawValue) == true }
    }

    /// Whether closing `tabs` can ask at all (a live terminal and a warning
    /// setting on), before any terminal is asked what it runs.
    static func asks(_ tabs: [TabModel], services: AppServices) -> Bool { reads(tabs, services: services) != nil }

    /// The warnings, and what closing `tabs` reads first (cmux-window-rules `close::reads`); nil: nothing asks.
    private static func reads(_ tabs: [TabModel], services: AppServices) -> (warnings: WindowRules.Warnings, reads: WindowRules.Reads)? {
        let snapshot = services.settings?.snapshot
        let warnings = WindowRules.Warnings(warnTab: snapshot?.warnBeforeClosingTab ?? CmuxConfigSnapshot.warnBeforeClosingTabDefault,
                                            warnAgent: snapshot?.warnBeforeClosingAgentSession ?? CmuxConfigSnapshot.warnBeforeClosingAgentSessionDefault)
        let facts = tabs.map { WindowRules.ClosingTab($0, agentAtWork: $0.agent.map { $0.state == .working || $0.state == .blocked } ?? false) }
        return WindowRules().closeReadsFailingClosed(facts, warnings).map { (warnings, $0) }
    }

    /// The question for closing `tabs` (a tab, a selection, a tab group), or nil to close at once (only a working
    /// agent or a foreground program asks), plus each terminal it asked and its answer.
    /// `confirmed`: a terminal that gives no answer asks, and counts as running its title: only a confirmed "no program"
    /// closes it without the question (lead, #31875).
    static func promptAndAnswers(closing tabs: [TabModel], on daemon: DaemonService, services: AppServices,
                                 confirmed: Bool = false) async -> (prompt: DestructiveConfirmation.Prompt?, asked: RunningPrograms) {
        guard let (warnings, reads) = reads(tabs, services: services) else { return (nil, [:]) }
        let others = reads.others.filter(tabs.indices.contains).map { tabs[$0] }
        let answers = warnings.warnTab ? await daemon.processAnswers(of: others, tabClose: true) : [:]
        let asked = others.compactMap { tab in answers[tab.surface].map { answer -> WindowRules.TerminalAnswer in
            switch answer {
            case .program(let program): .init(title: tab.displayTitle, answered: true, program: program)
            case .noAnswer: .init(title: tab.displayTitle, answered: false, program: nil)
            }
        } }
        let warning = WindowRules().closeWarningFailingClosed(agents: reads.agents, answers: asked, unansweredAsks: confirmed, warnings, titles: others.map(\.displayTitle))
        return (warning.map { prompt($0, closing: tabs) }, RunningPrograms(answers, of: others, unansweredRunsTitle: confirmed))
    }

    static func prompt(_ warning: WindowRules.Warning, closing tabs: [TabModel]) -> DestructiveConfirmation.Prompt {
        let title = tabs.count == 1 ? ConfirmationStrings.closeTitle(tabs[0].titleText) : ConfirmationStrings.closeTabsTitle(tabs.count)
        switch warning {
        case .agent(let agent):
            return .init(title: title, body: ConfirmationStrings.agentStillWorking(agent ?? ConfirmationStrings.theAgent),
                         button: ConfirmationStrings.close, suppresses: CmuxConfigSnapshot.warnBeforeClosingAgentSessionPath)
        case .programs(let programs, let unanswered):
            let body = [programs.isEmpty ? nil : ConfirmationStrings.stillRunning(programs.joined(separator: ", ")),
                        unanswered.isEmpty ? nil : ConfirmationStrings.noAnswer(unanswered.joined(separator: ", "))].compactMap { $0 }
            return .init(title: title, body: body.joined(separator: " "), button: ConfirmationStrings.close, suppresses: CmuxConfigSnapshot.warnBeforeClosingTabPath)
        }
    }
}

/// Closing and renaming a targeted tab (`TabLifecycle`), in any workspace.
extension TabLifecycle {
    /// With an explicit tab target the tab may be in any workspace; without
    /// one, the focused pane's selected tab (session-local browser tabs too).
    static func close(_ ctx: AppActionContext, _ invocation: ActionInvocation) {
        guard invocation.target?.kind == .tab || invocation["tab"]?.targetValue != nil else {
            // The burst bench's marks name the key event that ran this press (its press time).
            let trace = ctx.services.burstTrace
            let input = trace.isArmed ? ctx.registry.dispatchingInputEvent()?.timestamp ?? invocation.inputTimestamp : nil
            // Cmd-W while the focus a creation asked for is still on its way (Cmd-D, then Cmd-W at
            // once: its pane may have no controller yet, and the old pane still has the focus): the
            // creation it focuses closes, never the old pane's tab (CancelledCreation).
            if let content = ctx.focusedContent, case .tab(let id)? = content.focus.state.expectation?.key, content.daemon.cancelCreation(tab: id) {
                trace.mark(.creationCancelled, input: input)
                ctx.services.keyRouter.creationInputCoordinator.drop(tab: id, in: content.contentView.window); return content.showCancelledCreation()
            }
            // A press aimed at a pane the last close emptied (made before the frame showing the
            // focus elsewhere was presented, or a repeat of the held key that emptied it) closes
            // nothing, and says so (PaneCloseAim, Leo 2026-10-21, Lawrence 2026-10-23); the refusal
            // HUD marks it `refusal` for the burst bench.
            let press = TabCloseGuard.press(ctx, invocation)
            if invocation.origin == .user, let focus = ctx.focusedContent?.focus, focus.aimsAtEmptiedPane(press) {
                return ctx.refuse(RefusalStrings.closeAimedAtClosedPane)
            }
            guard let (pane, selected) = ctx.tab(invocation) else { return }
            defer { pane.workspace?.showCancelledCreation() } // a close of a pending split's stand-in: the focus to a live pane now
            // A Cmd-W while the last one's close still asks the daemon closes the next tab (TabCloseGuard).
            guard let id = invocation.origin == .user ? TabCloseGuard.cmdWTarget(selected, in: pane) : selected else { return }
            // The user's Cmd-W closes a pinned tab like any other, as Chrome's does (cmux-ad i8); the close
            // selects by the one close-selection rule (TabCloseSelection: its opener's family, else the next tab). Only Home's tab is kept.
            if invocation.origin == .user {
                // Several selected tabs close together (Chrome).
                if let selected = pane.stripModel.keyboardCloseSelection(id) {
                    let empties = TabCloseGuard.empties(pane, closing: selected)
                    if empties { pane.workspace?.focus.noteEmptied(pane.paneKey, by: press) }
                    trace.closed(tabs: selected.map(\.rawValue), emptiesPane: empties, input: input)
                    return CloseUndoToasts.close(in: pane, selected)
                }
                switch pane.stripModel.keyboardClose(id) {
                case .close: break
                case .select(let next): return pane.select(next)
                // Cmd-W in the Home Chief pane: nothing to close there, so no notice either.
                case .ignore: return
                }
            }
            let empties = TabCloseGuard.empties(pane, closing: [id])
            if invocation.origin == .user {
                if empties { pane.workspace?.focus.noteEmptied(pane.paneKey, by: press) }
                trace.closed(tabs: [id.rawValue], emptiesPane: empties, input: input)
            }
            // A link's tab outside the pane it was clicked in gives the focus back there, only as
            // its pane closes with it; while the pane has tabs, the focus stays (LinkOpener).
            let back = ctx.services.linkOpener.returnPane(closing: id, in: pane, emptiesPane: empties)
            // A user's Cmd-W gets an undo toast (REOPEN-CLOSED); automation does not.
            CloseUndoToasts.close(in: pane, [id])
            if let back, let content = back.workspace { PaneHandlers.focus(back.layoutPaneID, in: content) }
            return
        }
        guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
        if let controller = ctx.services.paneController(for: pane) {
            return CloseUndoToasts.close(in: controller, ctx.actingTabs(invocation, controller, StripTabID(tab.id)))
        }
        let daemon = ctx.services.daemon(for: pane)
        if ProvisionalTab.isProvisional(surface: tab.surface) { _ = daemon.cancelCreation(tab: tab.id); return }
        let command = daemon.closeCommand(for: tab, closeSizing: LayoutSizingCoordinator.closePolicy(daemon: daemon, layoutModel: nil))
        if tab.kind == .remoteTerminal { ctx.services.remoteTerminals.viewClosed(tab) }
        ctx.send(command.label, command.run)
    }

    /// The explicitly targeted tab when no window shows it (rename and pin
    /// then go straight to the daemon; shown tabs use the strip's path).
    fileprivate static func hiddenTab(_ ctx: AppActionContext, _ invocation: ActionInvocation) -> TabModel? {
        guard invocation.target?.kind == .tab || invocation["tab"]?.targetValue != nil,
              let (tab, pane) = ctx.daemonTab(invocation), ctx.services.paneController(for: pane) == nil else { return nil }
        return tab
    }

    /// Renames a hidden targeted tab. Returns false when the tab is shown
    /// (or not targeted) and the caller should take the strip path.
    static func renameHidden(_ ctx: AppActionContext, _ invocation: ActionInvocation, name: String?) -> Bool {
        guard let tab = hiddenTab(ctx, invocation), let name else { return false }
        let surface = tab.surface
        ctx.send("rename-surface") { try await $0.renameTab(surface, to: name) }
        return true
    }
}
