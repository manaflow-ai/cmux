import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextPages
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextAgentLanes; import CmuxNextAgentPane; import CmuxNextUpdater
import CmuxNextWebUpdates
import Observation

extension UpdaterService {
    /// Wires the updater to the App: the sheet (failure details, managed
    /// policy, required version), and a relaunch into an update that keeps
    /// every terminal and agent (no quit sheet; the footer pill's tooltip
    /// says so, SIDEBAR-FOOTER-MINIMAL). `simulating` is Debug Settings
    /// "Simulate pending update" (DEV and NIGHTLY; elsewhere it stays off).
    func attach(sheet: UpdateSheetController, services: AppServices, simulating: @escaping @MainActor @Sendable () -> Bool) {
        presentUpdateUI = { [weak services] in sheet.present(in: services?.windows.active?.window) }
        useReopenHelpers(app: Bundle.main.bundleURL, bundleIdentifier: Bundle.main.bundleIdentifier ?? "") { [weak services] stop in services?.quit.onQuitRefused = { stop() } }
        onNextQuitRefused = { [weak services] action in services?.quit.onQuitRefused = action }
        let activity = UpdateAgentActivity(environment: QuitAgents.environment(services), liveCensus: { AgentTurnStateFeed.shared?.liveCensus(for: $0) })
        relaunchBlockers = { [weak self, weak services, activity] in services.map { activity.applying(to: $0.machines.local.currentRelaunchBlockers(quietInput: self?.idleInstallQuiet, tabActivity: StatusMapping.shared.relaunchTabActivity)) } ?? .daemonUnavailable }
        // Before the settings apply (`apply(_:)`): Update When Idle installs nothing without its gate (UpdateIdleGate).
        let idle = UpdateIdleGate(activity: activity, daemon: services.machines.local, tabActivity: StatusMapping.shared.relaunchTabActivity) { [weak services] in services?.agentTabs.unsentDrafts.count }
        useIdleGate(idle.answer, nextCheck: idle.nextCheck)
        // Restart to Update is a plain quit and relaunch, no afterimage (Leo, 2026-11-24: "not the wannabe smooth transition thing"):
        // the windows leave as the quit starts, the relaunched app restores them the normal way; a failed install brings them back (`UpdateWindowHandoff`).
        let handoff = UpdateWindowHandoff(unsaved: services.quitUnsaved)
        willRelaunch = { [weak self, weak services] in services?.quit.origins.record(.explicit(self?.relaunchEndsSessions == true ? .endKeepLayout : .keep)); services?.windows.keepsOrder = true; services?.windows.captureGeometry(); services?.windows.recordSaver.layoutCache.flushNow(force: true) }
        handoff.savesBeforeLeaving = { [weak services] in guard let services else { return }; await UpdateWindowHandoff.runSavesConcurrently(prepare: { services.windows.recordSaver.launchImages.windowsChanged() }, windows: { await services.windows.recordSaver.launchImages.captureForQuit(); await services.windows.recordSaver.launchRecord.flush() }, agents: { await AgentQuitFiles.saveImages(services.agentTabs) { AgentQuitFiles.isIncognito($0, in: services) } }, pages: { await services.cache.savePageFramesForQuit() }) }; handoff.pausesPictures = { [weak services] in services?.launchImages.pictures?.stop() }; handoff.cameBack = { [weak services] in services?.windows.keepsOrder = false; services?.launchImages.pictures?.resume() }; handoff.attach(to: self)
        isSheetPresented = { sheet.isPresented }
        sheet.onDismiss = { [weak self] in self?.updateSheetClosed() }
        // The check's progress and result show on the sidebar's notice card; with the
        // active window's sidebar hidden (or no window) nothing would show, so the sheet
        // answers instead (never a check with no visible feedback).
        showsIndicator = { [weak services] in (services?.windows.active).map { !$0.state.sidebarHidden } ?? false }
        openChangelog = { [weak services] in services.map { ChangelogPageTab.open($0) } ?? false }
        // "See What's New" on the Updated card: the React changelog page
        // for the releases this update crossed (`#/?from=&to=`).
        openChangelogSpan = { [weak services] from, to, target in services.map { ChangelogPageTab.open($0, from: from, to: to, at: target) } ?? false }
        openReleaseNotesURL = { [weak services] url in
            guard let services, url.scheme == "https" else { return false }
            SidebarCardFeed.openUpdateLink(url, services: services); return true }
        // What's New shows after every update unless `updates.showWhatsNew` is turned off (user 13935: no Labs gate).
        whatsNew.isItemEnabled = services.settings?.snapshot.updates.showWhatsNew != false
        // What's New after an update: bundled documents and this feed's digests.
        whatsNew.load()
        // The Updated card's change list when the update record has none (2026-10-20).
        loadCurrentBuildNotesIfNeeded()
        runAllowListedAction = { [weak services] id in
            guard PageDescriptor.changelogTryItActions.contains(id) else { return }
            _ = services?.registry.perform(ActionID(rawValue: id), invocation: ActionInvocation(origin: .user))
        }
        attachTips(registry: services.registry)
        UpdateSimulation(updater: self).follow(simulating)
        attachInstallCheck(canary: { [host = services.agentTabs.host as? AcpmuxHost] in switch await host?.installCanary() { case nil: nil; case .passed: .passed; case .refused(let r, let retry): .refused(r, retryable: retry); case .inconclusive(let r): .inconclusive(r) } }) { [weak services] title, body in services?.daemon.send("install check notice") { try await $0.notify(title: title, body: body, level: .error, source: NotificationSource.cli.rawValue) } }
        #if DEBUG || CMUX_BENCH_HOOKS
        UpdateHarnessProbe.install(updater: self)
        #endif
    }

    /// The tips card (BOTTOM-LEFT-CARDS K1): "Try It" runs the catalog
    /// action as the user's own; the user's own runs mark features used
    /// (local only); a return to cmux may pick the next day's tip.
    func attachTips(registry: ActionRegistry) {
        runTipAction = { [weak registry] action in
            guard TipCatalog.actions.contains(action) else { return }
            _ = registry?.perform(ActionID(rawValue: action), invocation: ActionInvocation(origin: .user))
        }
        registry.runObserver = { [weak self] id, invocation in
            guard invocation.origin == .user else { return }
            self?.markTipActionUsed(id.rawValue)
        }
        refreshTipOnActivation()
    }

    /// Follows `updates.*` in cmux.json (R114): the gate's preferences and
    /// Sparkle's schedule and download behavior.
    func follow(_ settings: SettingsController) {
        settingsObservation?.cancel()
        // The update card's Automatic Updates box and the tip card's Never Show Tips write the
        // same settings as Settings (UPDATE-CARD); the change returns through the observation below.
        writesSettings(to: settings)
        settingsObservation = Task { [weak self, weak settings] in
            guard let settings else { return }
            await settings.waitForLoad(atLeast: 1)
            for await (updates, announcements, tips, _) in ObservationStream({
                (settings.snapshot.updates, settings.snapshot.announcements, settings.snapshot.sidebarSections.showsTips, settings.snapshot.previewFeatures)
            }) {
                self?.apply(updates)
                let whatsNewEnabled = updates.showWhatsNew
                if self?.whatsNew.isItemEnabled != whatsNewEnabled { self?.whatsNew.isItemEnabled = whatsNewEnabled }
                if self?.whatsNew.isItemEnabledKnown == false { self?.whatsNew.isItemEnabledKnown = true }
                if self?.tipsEnabled != tips { self?.tipsEnabled = tips }
                self?.announcementsFetch = announcements.fetch
                if self?.announcementsEnabled != announcements.enabled { self?.announcementsEnabled = announcements.enabled }
            }
        }
    }
}
