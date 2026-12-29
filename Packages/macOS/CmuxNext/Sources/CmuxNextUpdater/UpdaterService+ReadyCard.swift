import CmuxUpdater; public import CmuxNextCompat
public import Foundation

/// UPDATE-CARD: the staged update card's content, its release notes
/// (fetched once when the update is staged, never on hover) and its
/// Automatic Updates checkbox (`updates.downloadAutomatically`, written by
/// the App's settings path).
extension UpdaterService {
    /// The card while an update is staged or installing; nil otherwise and,
    /// for a staged update, under `updates.notify` silent (``footerPill``)
    /// or closed or snoozed by its x (``updateSnooze``) until the user asks
    /// to check (the check clears the close first): Sparkle skips checks
    /// while an update waits, so a check answers with the waiting update,
    /// never nothing. Installing always shows.
    public var readyCard: UpdateReadyCard? {
        guard let pill = footerPill ?? askedWhileStaged else { return installedBuildCard }
        // An install the person followed on the notice card stays there (``UpdateCard/installing``).
        if pill == .installing, flow.card(downloadsAutomatically: true) == .installing { return nil }
        if pill == .ready, case .ready(let version) = flow.phase,
           updateSnooze.hides(version: version, at: now()) { return nil }
        let notes = UpdateReadyNotes(version: stagedVersion, notes: stagedNotes, fullNotesURL: stagedReleaseNotesURL)
        return UpdateReadyCard(version: stagedVersion, majorUpgrade: identity.isMajorUpgrade(to: stagedVersion), isInstalling: !pill.isEnabled,
                               waiting: installClickWaiting, automaticUpdates: automaticUpdates, notes: notes,
                               changelog: stagedChangelog, failure: UpdateInstallFailure.forStaged(stagedBuild(), failed: failedInstall),
                               heldBy: relaunchHold.flatMap { $0.surfaced ? $0.reason : nil })
    }

    /// The card for a newer build already installed on disk, with no update staged: the same
    /// Restart to Update (``relaunchIntoInstalledBuild()``); nil while Sparkle holds an update, the
    /// install runs, or the person hid it (``updateSnooze``).
    private var installedBuildCard: UpdateReadyCard? {
        guard relaunchInstalledBuild != nil, let installed = installedNewerBuild, flow.phase != .installing,
              !updateSnooze.hides(version: installed.displayVersion, at: now()) else { return nil }
        return UpdateReadyCard(version: installed.displayVersion, majorUpgrade: identity.isMajorUpgrade(to: installed.shortVersion), isInstalling: false,
                               waiting: installClickWaiting, automaticUpdates: automaticUpdates,
                               notes: UpdateReadyNotes(version: installed.displayVersion, notes: installedBuildNotes,
                                                       fullNotesURL: channelReleaseNotesURL))
    }

    /// The staged update's pill when the user asked to check while it waits.
    private var askedWhileStaged: UpdateFooterPill? {
        guard flow.userAsked, case .ready = flow.phase, !stagedPulledHeld else { return nil }
        return .ready
    }

    /// The staged update's published release notes, or its channel's releases page.
    public var stagedReleaseNotesURL: URL? {
        controller?.stagedUpdate.flatMap(Self.publishedReleaseNotesURL) ?? channelReleaseNotesURL
    }

    /// The checkbox: writes the setting; the setting's change comes back
    /// through ``configure(checkAutomatically:checkInterval:downloadAutomatically:metered:ring:)``.
    public func setAutomaticUpdates(_ on: Bool) {
        writeSetting?(.automaticUpdates, on)
    }

    /// Follows the flow's phase: a staged update records its version and
    /// loads its notes once; installing keeps both; anything else clears.
    func followStagedUpdate(_ phase: UpdateIndicatorPhase) {
        switch phase {
        case .ready(let version):
            if let version, stagedVersion != version { stagedVersion = version }
            loadStagedNotes()
            loadStagedPullRequests()
            prewarmStagedUpdate()
        case .installing:
            break
        case .hidden, .checking, .downloading, .available, .note:
            stagedNotesTask?.task.cancel()
            stagedNotesTask = nil
            if stagedVersion != nil { stagedVersion = nil }
            if stagedNotes != nil { stagedNotes = nil }
            clearStagedPullRequests()
        }
    }

    /// Reads the staged build's verified notes (once per build).
    private func loadStagedNotes() {
        guard let build = stagedBuild(), stagedNotesTask?.build != build else { return }
        stagedNotesTask?.task.cancel()
        let load = notesLoader ?? { [releaseNotes] build in await releaseNotes?.notes(for: build) }
        let task = Task { [weak self] in
            let notes = await load(build)
            guard let self, !Task.isCancelled, self.stagedNotesTask?.build == build else { return }
            self.stagedNotes = notes
            self.log.append("staged notes: \(build) \(notes == nil ? "none" : "\(notes?.changeItems.count ?? 0) changes")")
        }
        stagedNotesTask = (build, task)
    }

    /// DEV/NIGHTLY screenshots (`debug.updater {action: "available"}`): shows found `version`, not
    /// downloaded; `asked` shows it as a Check for Updates' result (the notice card), else as a
    /// scheduled check's (the sidebar footer's Update Available). Nothing downloads.
    public func debugShowFound(version: String, asked: Bool) {
        if asked {
            send(.checkRequested)
            debugIndicatorPhase = .checking
        }
        debugIndicatorPhase = .available(version: version)
    }

    /// DEV/NIGHTLY screenshots (`debug.updater {action: "stage"}`): shows a
    /// staged `version` with `notes`, no download; nil clears it.
    public func debugStage(version: String?, notes: ReleaseNotes?) {
        guard let version else {
            newestFetch = nil
            debugIndicatorPhase = nil
            return
        }
        debugIndicatorPhase = .ready(version: version)
        stagedNotes = notes
        stagedPullRequests = notes.map { BuildPullRequests(notes: [$0]) }
    }
}
