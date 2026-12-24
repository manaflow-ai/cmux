import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextHomeEngine
import CmuxNextOnboarding
import CmuxNextSettings
import CmuxNextTerminal
import os

/// Runs a quit (user decision 2026-09-30). `applicationShouldTerminate`
/// hands every quit here: it takes the origin (`QuitOriginTracker`), asks
/// about unsaved documents, decides (`QuitPolicy`; no quit asks how to quit, and Cmd-Q, the menu and the Dock
/// quit the app only, CMUX-630), then completes (`QuitSteps`, CmuxNextControl): save and close windows, and
/// for End end the local terminals and stop the local daemon. A failed end
/// step shows `QuitFailureAlert` (Retry or Quit Anyway). Remote sessions are
/// never ended.
@MainActor
final class QuitCoordinator {
    let origins = QuitOriginTracker()
    /// "Some sessions did not end", while it shows.
    private(set) var failureAlert: QuitFailureAlert?
    /// A quit is in progress (deciding, asking or completing).
    private(set) var isQuitting = false
    /// Runs once when the next quit is refused (an update's relaunch behind waits on that quit).
    var onQuitRefused: (() -> Void)?
    /// Cmd-Q's guard against an accidental quit (`app.warnBeforeQuitShortcut`, https://github.com/manaflow-ai/cmux/issues/48621).
    let shortcutGuard = QuitShortcutGuard()
    /// The "Quit cmux?" question's dialog id, while it shows.
    private var shortcutQuestion: Int?
    /// Which question the open one is: its answer after it was ended counts for nothing.
    private var shortcutAsk: UUID?
    private unowned let services: AppServices
    /// The quit hook's participants (`AppServices.quitUnsaved`; tests replace it).
    var unsaved: QuitUnsavedRegistry
    /// The app's main-thread watchdog (AppDelegate): a quit that is ending
    /// stops its debug hang assertion.
    weak var watchdog: MainThreadWatchdog?
    /// Ends the process if the engine stop never returns (cx-ccjnn), recording the agent panes' state
    /// files still saving then (`AgentPaneStateLoss`). Tests replace it.
    var deadline: QuitDeadline
    /// Holds each quit step to its limit and marks its end in the launch marks (tests replace it).
    var steps = QuitStepLimiter(mark: { DebugTimings.markLaunch($0) })
    /// Chromium's close, the quit's last engine step (tests replace it). An app quit closes every page
    /// without its beforeunload (`cmux_shim_close_all` answers any question with Leave), then `engineWillStop`.
    lazy var closeEngines: @MainActor () async -> Void = { [weak self] in
        await self?.services.cache.cef.shutdown(timeout: QuitDeadline.boundedEngineCloseWait(remaining: self?.deadline.timeLeft(margin: QuitDeadline.replyMargin)), stopsEngine: self?.services.updater.relaunchingForUpdate != true, beforeEngineStop: { await self?.engineWillStop() }) // an update's relaunch skips CefShutdown (ask-ad4a68e740)
    }

    /// Right before CefShutdown, which never returned before the 4 s deadline in the quit hang files (cmuxterm-hq#8608, #11994): the windows
    /// go (a decided quit looks done), the drafts the closing pages queued reach disk, and the process ends `engineShutdownLimit` later.
    func engineWillStop(hide: () -> Void = { for window in NSApp?.windows ?? [] where window.isVisible { window.orderOut(nil) } }) async {
        hide()
        await services.stateFilesDrained()
        deadline.endSooner(after: QuitDeadline.engineShutdownLimit, reason: "CefShutdown began")
    }
    #if DEBUG || CMUX_BENCH_HOOKS
    /// `debug.quit {wedge_engine_stop: true}`: the next quit's engine stop
    /// blocks the main thread for good, as a wedged CefShutdown did (cx-ccjnn).
    var wedgesEngineStop = false
    #endif
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.quit")

    init(services: AppServices) {
        self.services = services
        unsaved = services.quitUnsaved
        deadline = QuitDeadline(reason: "its quit deadline was armed (a keep quit decided, or an End quit's engines began to stop)", end: services.quitDeadlineEnd())
        shortcutGuard.onDisarm = { [weak self] in self?.endShortcutQuestion() }
        shortcutGuard.onHeldQuit = { [weak self] in self?.requestQuit(.interactive) }
    }

    /// Whether this run of Quit waits instead (`QuitShortcutGuard.holds`): the shortcut's first press
    /// asks "Quit cmux?" in the active window (Quit, Cancel, "Don't ask again").
    func holdsShortcutQuit(_ invocation: ActionInvocation) -> Bool {
        let target = services.inputDispatch.event?.window ?? NSApp?.keyWindow
        let inTour = target.map { services.onboarding.immersiveController?.isLockingWindow($0) == true } ?? false
        let enabled = !isQuitting && !inTour
            && (services.settings?.snapshot.warnBeforeQuitShortcut ?? CmuxConfigSnapshot.warnBeforeQuitShortcutDefault)
        return shortcutGuard.holds(invocation, event: services.inputDispatch.event, enabled: enabled,
                                    qwerty: services.registry.matchesQwertyPositions) { [weak self] in self?.askShortcutQuit($0) ?? false }
    }

    /// The question; its "Don't ask again" with Quit turns `app.warnBeforeQuitShortcut` off.
    private func askShortcutQuit(_ shortcut: String) -> Bool {
        guard let window = sheetWindow() ?? services.windows.active?.window, window.isVisible else { return false }
        let prompt = Self.shortcutPrompt(shortcut)
        let asked = UUID()
        shortcutAsk = asked
        // A dialog the window already shows would queue the question out of sight: it opens in the app's own panel then.
        let busy = CmuxDialogCenter.shared.dialogBlockingKeys(in: window) != nil
        shortcutQuestion = DestructiveConfirmation.present(prompt, in: window, settings: services.settings, scope: busy ? .app : nil) { [weak self] quit in
            // A question ended by a second press or a held shortcut (`endShortcutQuestion`) has nothing left to do.
            guard let self, shortcutAsk == asked else { return }
            shortcutAsk = nil
            shortcutQuestion = nil
            shortcutGuard.disarm()
            if quit { requestQuit(.interactive) }
        }
        return true
    }

    /// "Quit cmux?": Cancel, Quit (Return), and "Don't ask again" for `app.warnBeforeQuitShortcut`.
    static func shortcutPrompt(_ shortcut: String) -> DestructiveConfirmation.Prompt {
        DestructiveConfirmation.Prompt(title: QuitStrings.shortcutQuestionTitle, body: QuitStrings.shortcutQuestionBody(shortcut),
                                       button: QuitStrings.shortcutQuestionQuit, suppresses: CmuxConfigSnapshot.warnBeforeQuitShortcutPath)
    }

    /// The guard disarmed while asking: only a quit does that (a second or held Cmd-Q, a quit the guard
    /// lets through), so the question ends as Quit and a checked "Don't ask again" still counts.
    private func endShortcutQuestion() {
        let id = shortcutQuestion
        shortcutAsk = nil
        shortcutQuestion = nil
        if let id { CmuxDialogCenter.shared.press(id, button: DestructiveConfirmation.confirmID) }
    }

    /// Records the origin, then starts AppKit's termination. A quit already
    /// running ignores a repeat.
    func requestQuit(_ origin: QuitOrigin) {
        guard !isQuitting else { return }
        origins.record(origin)
        // From a run-loop callout, not from inside the caller's main-queue
        // job (control socket, palette): terminateLater spins a nested run
        // loop, and the save Task could never get the main queue.
        NSApplication.terminateFromRunLoop { SheetDismissal.endAll() }
    }

    /// SIGTERM, SIGINT, SIGHUP (`QuitSignal`): Quit, keep sessions, never an alert. Dev
    /// tooling quits tagged apps this way (scripts/lib/stop-app-instances.sh)
    /// and must never wait on one. An open failure alert is answered with
    /// Quit Anyway; a quit already completing is left to finish.
    func terminateFromSignal() {
        if let failureAlert { return failureAlert.answerQuitAnyway() }
        guard !isQuitting else { return }
        requestQuit(.signal)
    }

    func shouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A second Quit that reached AppKit directly (Dock, menu) waits for the first.
        guard !isQuitting else { return .terminateLater }
        isQuitting = true
        DebugTimings.markLaunch("quit.requested")
        // Quit (menu, Cmd-Q, socket) never waits on another open sheet.
        SheetDismissal.endAll()
        let origin = origins.consume(appleEventReason: NSAppleEventManager.shared().quitReason)
        let behavior = services.settings?.snapshot.quitBehavior ?? QuitBehaviorSetting.fallback
        logger.notice("quit origin=\(String(describing: origin), privacy: .public) behavior=\(behavior.rawValue, privacy: .public)")
        let reply = QuitReplyWatchdog.started { sender.reply(toApplicationShouldTerminate: $0) } // replies if the Task below cannot
        // [services]: the quit task pins the app's services until it ends (cx-6so P1b).
        Task { @MainActor [services] in
            services.windows.recordSaver.layoutCache.flushNow() // the layout as seen, before anything leaves the screen
            let choice = QuitPolicy.decide(origin, behavior: behavior)
            // Unsaved documents (R96 quit hook) are the only question a quit can ask.
            // cmux Classic's windows come after them, with Classic's own question and last save.
            guard await reply.holding({
                guard await resolveUnsaved(origin) else { return false }
                return await services.classic.readyToQuit(asking: asksClassic(origin))
            }) else { // the person may be asked
                isQuitting = false
                services.classic.quitWasRefused()
                reply.send(false)
                quitRefused()
                return
            }
            await complete(choice, reply)
        }
        return .terminateLater
    }

    /// The quit was refused: whatever waited on it learns so, once.
    private func quitRefused() {
        let refused = onQuitRefused
        onQuitRefused = nil
        refused?()
    }

    /// The unsaved step for `origin` (`QuitUnsavedStep.resolve`).
    private func resolveUnsaved(_ origin: QuitOrigin) async -> Bool {
        // A window-scoped dialog would appear inside the tour's covered workspace.
        let window = services.onboarding.immersiveController?.isPresented == true ? nil : sheetWindow()
        return await QuitUnsavedStep.resolve(origin, registry: unsaved, scope: window.map { .window($0) } ?? .app,
                                             writeDrafts: { [drafts = services.recoveryDrafts] in await drafts.writePending() })
    }

    /// Classic may ask about its busy terminals when a person quits here or restarts to update (its programs end with this process).
    private func asksClassic(_ origin: QuitOrigin) -> Bool {
        origin == .interactive || services.updater.relaunchingForUpdate
    }

    private func complete(_ choice: QuitSessionsChoice, _ reply: QuitReplyWatchdog) async {
        logger.notice("quit choice=\(choice.rawValue, privacy: .public)")
        DebugTimings.markLaunch("quit.decided")
        services.classic.willTerminate()
        let services = services
        // Sparkle installs a staged update as the app exits unless `updates.installOnQuit` is off
        // (then cancelled now), once the rollback keep ends (bounded); its relaunch is a hand-off.
        await services.updater.prepareForQuitAfterKeep()
        // A keep quit ends within `keepQuitLimit` from here, whatever any step below does (slow quit,
        // 2026-10-20); an End quit arms it once its sessions ended. An update's relaunch is expected.
        if !choice.ends {
            deadline.arm(after: QuitDeadline.keepQuitLimit)
            if services.updater.relaunchingForUpdate { await QuitAgents.environment(services)?.expectRelaunch() }
        } else { reply.hold() } // End's failure alert waits on the person
        // The quit is decided: an end before AppKit's reply (a bounded wait's SIGKILL, a slow Chromium shutdown) is still
        // a quit the user asked for, not a crash. Awaited (500 ms bound) so `quitting` is on disk first; written off main.
        await services.crashRecovery.quitBegan()
        DebugTimings.markLaunch("quit.marked")
        // Share the quit budget with saving the windows and daemon state.
        let helperPanes = (services.pages.provider(.remoteLayer) as? RemoteLayerPageService)?.panes
        async let helpersFinished: Void? = helperPanes?.prepareForQuit()
        await quitSteps(choice).run(ends: choice.ends)
        _ = await helpersFinished
        await steps.run("output", limit: .milliseconds(250)) { await services.environment.output.settled() } // the last lines for standard error (a confirmation's answer, a note) reach it before the reply; past the limit the quit goes on without them
        DebugTimings.markLaunch("quit.replied")
        reply.send(true)
    }

    /// The quit's steps after the decision `choice` (`QuitSteps.run`).
    func quitSteps(_ choice: QuitSessionsChoice) -> QuitSteps {
        let services = services, steps = steps
        return QuitSteps(
            prepareWindows: { [steps] in
                let incognito = AgentQuitFiles.incognitoTabs(services.agentTabs, isIncognito: { AgentQuitFiles.isIncognito($0, in: services) })
                await QuitSaveSteps(
                    remoteSnapshots: { await services.remoteTerminals.saveSnapshots() },
                    agentComposers: { await services.agentTabs.relaunchWake.save(AgentQuitFiles.composers(services.agentTabs, isIncognito: { AgentQuitFiles.contains(incognito, $0) })) },
                    agentImages: { services.launchImages.pictures?.stop(); if let saved = services.updater.savedForRelaunch { await saved.value } else { await AgentQuitFiles.saveImages(services.agentTabs) { AgentQuitFiles.contains(incognito, $0) } } }, // a relaunch saved them while its windows were on screen (UpdateWindowHandoff.savesBeforeLeaving)
                    terminalFrames: {
                        await TerminalLaunchFrames.beside(services.environment.sidebarSnapshotFile?.url.deletingLastPathComponent())
                            .save(services.cache.terminals.mapValues(\.session))
                        await services.cache.cardPictures?.saveForQuit([:]); if services.updater.savedForRelaunch == nil { await services.cache.savePageFramesForQuit() } // and browser pages' (`BrowserPageFrames`); a relaunch saved them on screen
                    },
                    browserRecords: { await services.cache.browserTabs.flushRecords() },
                    windows: {
                        // Incognito windows' chats are purged before their spaces go (IncognitoChats), and
                        // the step waits for them: every quit, Keep included, waits for a step past its limit.
                        services.incognitoChats.closingForQuit(services)
                        await services.windows.prepareForTermination()
                        await services.incognitoChats.drain(); await services.daemon.connection?.flushLaunchSnapshot()
                    },
                    stopSavingWindows: { services.windows.stopSavingForTermination() },
                    sidebar: { await services.sidebarSnapshots.flush(); await KeptChatFacesFile.beside(folder: services.environment.sidebarSnapshotFile?.url.deletingLastPathComponent())?.save(store: services.daemon.store, icons: services.harnessIcons.icons, on: services.work) },
                    homeCache: { await services.home.flushCacheForQuit() },
                    cloud: { await services.iphone.quitting() } // phones hear cmux is not open (bounded)
                ).run(steps)
            },
            endLocalSessions: { await services.daemon.endSessionsAndStop(choice) },
            confirmFailures: { [weak self] failures in await self?.confirm(failures) ?? .quitAnyway },
            endLocalAgents: { [attempts = QuitAttempts()] in
                // The incognito chats' purges reach acpmux before its agents end.
                await services.incognitoChats.drain()
                // The Chief home's host ends with the sessions (home-state-ownership.md section 3),
                // and Home does not start it again.
                await services.home.brain.stop()
                let acpmux = QuitAgents.environment(services)
                // A Chief home whose acpmux is the attached daemon (`CMUX_NEXT_ACPMUX_ATTACH`) ends nothing there.
                if acpmux?.isAttached(to: services.home.chief.home.acpmuxHome) != true {
                    await ChiefHostStop.endChiefSessions(home: services.home.chief.home,
                                                         bundledBin: Bundle.main.resourceURL?.appendingPathComponent("bin", isDirectory: true))
                }
                await services.home.chief.shutdownForEndSessions()
                let keep = ChiefHostStop.appAcpmuxEndKeep(chiefUsesAppAcpmux: services.home.chief.home.usesAppAcpmux)
                return await QuitAgents.end(acpmux, keep: keep, waitForShutdown: attempts.isRetry())
            },
            stopBrowserEngines: { [weak self] in
                DebugTimings.markLaunch("quit.saved")
                // Drafts typed after the save step (while "Some sessions did not end" waited) reach disk
                // before the engines stop: nothing the user asked for comes after that (QuitSteps).
                // Nothing is written when nothing changed.
                await services.home.flushCacheForQuit()
                await services.windows.recordSaver.launchRecord.flush()
                await services.windows.recordSaver.layoutCache.flush()
                guard let self else { return }
                // CefShutdown runs on the main thread and can block it for good: from here the quit ends by a deadline whatever it
                // does (a keep quit's deadline is armed already and stays), and a debug build reports that hang, never asserts it.
                deadline.arm(after: QuitDeadline.engineStopLimit)
                watchdog?.endHangAssertions()
                #if DEBUG || CMUX_BENCH_HOOKS
                if wedgesEngineStop { deadline.wedgeMainThread(watchdog) }
                #endif
                // The agent panes' and paired phones' queued saves, before the engines stop (Chromium's shutdown watchdog can end
                // the process; held to the time their close does not need) and after (a closing agent page saves its draft): that
                // wait has no limit of its own; the deadline bounds it and records what was still saving.
                let spare = deadline.timeLeft(margin: QuitDeadline.replyMargin + QuitDeadline.engineCloseWait + QuitDeadline.cookieFlushReserve) ?? .zero
                await steps.run("state_files", limit: spare) { await services.stateFilesDrained() }
                await closeEngines()
                DebugTimings.markLaunch("quit.engines_stopped")
                await services.stateFilesDrained()
            },
            limiter: steps, timeLeft: { [deadline] in deadline.timeLeft(margin: QuitDeadline.replyMargin) }
        )
    }

    /// Shows "Some sessions did not end" and waits for the answer.
    private func confirm(_ failures: [EndSessionsFailure]) async -> QuitFailureAnswer {
        await withCheckedContinuation { continuation in
            let alert = QuitFailureAlert(failures: failures) { [weak self] answer in
                self?.failureAlert = nil
                self?.logger.info("quit end failures answer=\(String(describing: answer), privacy: .public)")
                continuation.resume(returning: answer)
            }
            failureAlert = alert
            alert.present(in: sheetWindow())
        }
    }

    /// The active shell window when it can carry a sheet.
    private func sheetWindow() -> NSWindow? {
        let candidates = [services.windows.active?.window, NSApp?.mainWindow] + services.windows.controllers.map(\.window)
        return candidates.compactMap { $0 }.first { $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil }
    }
}
