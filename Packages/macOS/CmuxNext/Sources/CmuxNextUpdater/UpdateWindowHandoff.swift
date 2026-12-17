import AppKit
import Foundation
public import CmuxNextDesign
import CmuxNextWakeups

/// Restart to Update opens the installed build beside this copy first (RFD 0082 path 1, ``UpdateBesideHandoff``):
/// it restores its windows, workspaces and sessions from the daemon held invisible while these stay on screen, and
/// only then does this copy quit. No picture stands in for a window: the windows on screen are always live ones. A
/// pane's page can be: the installed build's Chromium waits for this copy's exit (it holds the profile), so before it
/// opens, this copy saves the pages on screen (``saveBeforeBeside(then:)``) and the installed build draws each over its
/// pane until the live page paints its first frame (`AgentPaneLaunchImages`, `BrowserPageFrames`).
/// When the hand-off cannot run or times out (``UpdateHandoffRules/plan(_:)``: `CMUX_NEXT_UPDATE_HANDOFF=0`, unsaved
/// documents, an automatic install, Sparkle's own install), it is the plain quit and relaunch of the 2026-11-24
/// decision: Sparkle installs, the app quits, the relaunched app restores everything the normal way.
///
/// What this does is the quit's own look: when Sparkle commits to a relaunch the person asked for
/// (`updaterWillRelaunchApplication`, right before its installer finishes and quits the app), not at the
/// click, every visible window leaves the screen, as a quit's windows do, while the quit saves.
/// An install nobody clicked leaves the windows as they are. A click whose install never reaches the
/// installer (Sparkle gives up after 7 s: "An error occurred while starting the installer") brings them
/// back (``restore()``).
///
/// Windows are ordered out, never faded or made transparent (Leo, 2026-11-24: an alpha step read as "the
/// opacity of the window changed"). They stay alive, so the quit still saves their frames and layout.
/// Pictures of their pages need them on screen (an ordered-out window reads as not shown, and its page
/// draws nothing), so those are saved before the windows leave (``savesBeforeLeaving``): the quit after
/// them used to find no chat on screen and drop every saved page, and the relaunched agent panes came up
/// blank (Leo, 2026-11-24). With unsaved documents nothing changes: the quit asks about them on screen
/// (decision D2).
@MainActor
public final class UpdateWindowHandoff {
    private struct Hidden {
        weak var window: NSWindow?
        var ignoresMouse: Bool
        var animation: NSWindow.AnimationBehavior
    }

    /// Front first (`NSApp.orderedWindows`), so ``restore()`` brings them back in the same order.
    private var hidden: [Hidden] = []
    /// The windows were ordered out (``leaveScreen()``).
    private var orderedOut = false
    private let unsaved: QuitUnsavedRegistry
    /// Saves the pictures of the pages on screen for the next launch (set by the App: the agent chats' and the
    /// browser pages'), as the windows leave for a relaunch and before they do. The quit awaits it rather than
    /// saving again (``UpdaterService/savedForRelaunch``).
    public var savesBeforeLeaving: (@MainActor () async -> Void)?
    /// The relaunch did not happen and the windows came back (``restore()``): what ``savesBeforeLeaving`` paused resumes.
    public var cameBack: (@MainActor () -> Void)?
    /// Pauses the running picture saver as the windows leave (an ordered-out window shows no chat); ``cameBack`` resumes it.
    public var pausesPictures: (@MainActor () -> Void)?
    /// ``savesBeforeLeaving`` run at the Restart to Update click (with no pause of the running picture saver: the app
    /// may go on running), while the click's feed read and pre-warm wait run, and when it started. A relaunch within
    /// ``clickSaveFreshness`` of it uses that save, so its windows leave at once (ask-ad4a68e740).
    private var clickSave: (task: Task<Void, Never>, started: ContinuousClock.Instant)?
    /// How old the click's save may be for the relaunch to use it; an older one is saved again before the windows leave.
    static let clickSaveFreshness: Duration = .seconds(4)
    /// The longest the windows wait on screen (taking no clicks) for that save.
    static let saveLimit: Duration = .milliseconds(700)
    private weak var updater: UpdaterService?
    private var saveLimitTimer: DemandTimer?
    /// Opens the installed build beside this copy once the pages' pictures are saved (``saveBeforeBeside(then:)``).
    private var besideOpen: (@MainActor () -> Void)?

    public init(unsaved: QuitUnsavedRegistry) {
        self.unsaved = unsaved
    }

    /// Installs the updater's hooks: the windows leave as Sparkle commits to the relaunch, not at the click; a failed
    /// install brings them back.
    public func attach(to updater: UpdaterService) {
        // The updater keeps this handoff (it holds nothing of the updater's but this weak reference).
        self.updater = updater
        updater.hidesForRelaunch = { _ = self.hide() }
        updater.installAbandoned = { self.restore() }
        updater.picturesAtClick = { self.clicked() }
        updater.beside.savesBeforeBeside = { self.saveBeforeBeside(then: $0) }
        updater.beside.hasUnsavedDocuments = { !self.unsaved.unsaved().isEmpty }
    }

    /// Restart to Update was clicked: the pages on screen are pictured now, so the windows need not wait on screen
    /// for that when the relaunch comes (``saveBeforeLeaving()``).
    public func clicked() {
        guard hidden.isEmpty, unsaved.unsaved().isEmpty, let save = savesBeforeLeaving else { return }
        // task-owner: one save of the pages on screen per click; a relaunch soon after awaits it (saveBeforeLeaving).
        clickSave = (Task { await save() }, ContinuousClock.now)
    }

    /// A relaunch beside this copy (``UpdateBesideRelaunch/relaunchInstalled(_:environment:)``): the installed build reads the pages'
    /// pictures as it launches and draws each over its pane until that pane's live page paints, and its Chromium starts
    /// only once this copy has exited. So it opens (`open`) once the click's save of the pages on screen ended (the
    /// relaunch's ``clicked()``, when it is fresh, else one started here), or at ``saveLimit``: opened earlier, it read the
    /// last periodic pictures, or none, and its Chromium panes stood empty from its show until this copy's exit and their
    /// first paint (RFD 0082 path 1, risk 2). The running picture saver pauses so no later save replaces the set the build
    /// reads; the quit awaits the same save. With unsaved documents, or nothing to save the pictures, it opens at once.
    public func saveBeforeBeside(then open: @escaping @MainActor () -> Void) {
        guard hidden.isEmpty, besideOpen == nil, let save = besideSave() else { return open() }
        pausesPictures?()
        updater?.savedForRelaunch = save
        besideOpen = open
        let started = ContinuousClock.now
        let limit = DemandTimer(owner: "UpdateWindowHandoff.besideSaveLimit")
        saveLimitTimer = limit
        limit.schedule(after: Self.saveLimit) { @MainActor [weak self] in self?.openBeside(saved: false, after: ContinuousClock.now - started) }
        // task-owner: waits on the relaunch's one save (bounded by the timer above); ends with it.
        Task { [weak self] in
            await save.value
            self?.saveLimitTimer?.cancel()
            self?.openBeside(saved: true, after: ContinuousClock.now - started)
        }
    }

    /// The click's save when it is fresh (``clickSaveFreshness``), else a new one; nil with unsaved documents or no saver.
    private func besideSave() -> Task<Void, Never>? {
        let early = clickSave
        clickSave = nil
        if let early, ContinuousClock.now - early.started <= Self.clickSaveFreshness { return early.task }
        guard unsaved.unsaved().isEmpty, let save = savesBeforeLeaving else { return nil }
        // task-owner: one save of the pages on screen per relaunch beside; the quit awaits it (UpdaterService.savedForRelaunch).
        return Task { await save() }
    }

    private func openBeside(saved: Bool, after waited: Duration) {
        guard let open = besideOpen else { return }
        besideOpen = nil
        let ms = Int(waited / .milliseconds(1))
        updater?.log.append("relaunch beside: pages' pictures \(saved ? "saved" : "still saving") after \(ms) ms")
        #if DEBUG || CMUX_BENCH_HOOKS
        UpdateHarness.mark(saved ? "beside_pictures_saved" : "beside_pictures_limit")
        #endif
        open()
    }

    /// Takes every visible window off screen once the pages' pictures are saved; false when it did not
    /// (unsaved documents).
    @discardableResult
    public func hide() -> Bool {
        guard hidden.isEmpty, unsaved.unsaved().isEmpty else { return false }
        hidden = NSApp.orderedWindows.filter(\.isVisible).map {
            Hidden(window: $0, ignoresMouse: $0.ignoresMouseEvents, animation: $0.animationBehavior)
        }
        for entry in hidden { entry.window?.ignoresMouseEvents = true }
        leave(after: saveBeforeLeaving())
        #if DEBUG || CMUX_BENCH_HOOKS
        UpdateHarness.mark("windows_hidden.\(hidden.count)")
        #endif
        return true
    }

    /// Starts ``savesBeforeLeaving`` once per relaunch; the quit awaits the same task.
    private func saveBeforeLeaving() -> Task<Void, Never>? {
        let early = clickSave
        clickSave = nil
        if let early, ContinuousClock.now - early.started <= Self.clickSaveFreshness {
            pausesPictures?()
            updater?.savedForRelaunch = early.task
            return early.task
        }
        guard let save = savesBeforeLeaving else { return nil }
        pausesPictures?()
        // task-owner: one save of the pages on screen per relaunch; the quit awaits it (UpdaterService.savedForRelaunch).
        let task = Task { await save() }
        updater?.savedForRelaunch = task
        return task
    }

    /// Orders the windows out once `save` ended, or at ``saveLimit``.
    private func leave(after save: Task<Void, Never>?) {
        guard let save, !hidden.isEmpty else { return leaveScreen() }
        let limit = DemandTimer(owner: "UpdateWindowHandoff.saveLimit")
        saveLimitTimer = limit
        limit.schedule(after: Self.saveLimit) { @MainActor [weak self] in self?.leaveScreen() }
        // task-owner: waits on the relaunch's one save (bounded by the timer above); ends with it.
        Task { [weak self] in
            await save.value
            self?.saveLimitTimer?.cancel()
            self?.leaveScreen()
        }
    }

    /// Orders every hidden window out in one transaction, with no close animation: the windows leave whole in
    /// one frame, their alpha never changes. They stay alive, so the quit still saves their frames and layout.
    private func leaveScreen() {
        guard !hidden.isEmpty, !orderedOut else { return }
        orderedOut = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Order out back-to-front so AppKit never promotes a background window to key as the front window leaves.
        for entry in hidden.reversed() {
            guard let window = entry.window else { continue }
            window.animationBehavior = .none
            window.orderOut(nil)
        }
        CATransaction.commit()
    }

    /// Brings the hidden windows back as they were, in their old order (the front one last, so it is front).
    public func restore() {
        clickSave = nil
        besideOpen = nil
        saveLimitTimer?.cancel()
        saveLimitTimer = nil
        if updater?.savedForRelaunch != nil {
            updater?.savedForRelaunch = nil
            cameBack?()
        }
        for entry in hidden.reversed() {
            guard let window = entry.window else { continue }
            window.ignoresMouseEvents = entry.ignoresMouse
            if orderedOut { window.orderFront(nil) }
            window.animationBehavior = entry.animation
        }
        hidden = []
        orderedOut = false
    }
}
