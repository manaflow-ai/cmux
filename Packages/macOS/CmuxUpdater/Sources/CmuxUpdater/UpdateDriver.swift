import Foundation
@preconcurrency import Sparkle

/// The `SPUUserDriver` that translates Sparkle's update lifecycle into ``UpdateStateModel``
/// transitions for cmux's custom (non-Sparkle-UI) update surface.
///
/// Sparkle's `SPUUserDriver`/`SPUUpdaterDelegate` are `@MainActor`, so every callback runs on
/// the main actor and writes the model directly with no thread hopping. The minimum-display
/// and check-timeout delays are bounded, cancellable ``UpdateClock`` tasks. Host actions the
/// driver cannot perform itself (retry, relaunch prep) go through ``UpdateActionDelegate``.
@MainActor
final class UpdateDriver: NSObject, @preconcurrency SPUUserDriver {
    /// The state model this driver drives.
    let model: UpdateStateModel
    let log: any UpdateLogging
    private let clock: any UpdateClock
    let infoFeedURLProvider: () -> String?
    /// Whether the running build is a cmux DEV/staging build that is not on the public release
    /// train. When `true`, the driver must never surface the public appcast's update pill (see
    /// ``UpdateController/isDevLikeBundleIdentifier(_:)``).
    let isDevLikeBundle: Bool
    /// Host actions the driver delegates upward. Held weak; set by ``UpdateController``.
    weak var actionDelegate: (any UpdateActionDelegate)?
    /// Causal lifecycle signals consumed by ``UpdateController``.
    weak var eventDelegate: (any UpdateDriverEventDelegate)?

    private let minimumCheckDuration: TimeInterval = UpdateTiming.minimumCheckDisplayDuration
    private let checkTimeoutDuration: TimeInterval = UpdateTiming.checkTimeoutDuration
    private var lastCheckStart: Date?
    private var pendingCheckTransitionTask: Task<Void, Never>?
    /// The state captured by ``pendingCheckTransitionTask`` while its minimum-display delay is
    /// pending. Keeping it separately lets cancellation causally finish callbacks (especially a
    /// mandatory Sparkle update-choice reply) before the task drops its capture.
    private var pendingCheckTransitionState: UpdateState?
    private var checkTimeoutTask: Task<Void, Never>?
    private(set) var lastFeedURLString: String?
    /// Where the person's classic-or-NEXT choice is kept (``EditionPreference``): the app's own
    /// defaults, which cmux NEXT shares (one bundle id).
    let editionDefaults: UserDefaults
    /// This update cycle found an update while the choice is `next` (``EditionPreference``).
    var nextUpdateFoundThisCycle = false

    init(
        model: UpdateStateModel,
        log: any UpdateLogging,
        clock: any UpdateClock,
        isDevLikeBundle: Bool = false,
        editionDefaults: UserDefaults = .standard,
        infoFeedURLProvider: @escaping () -> String? = {
            Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        }
    ) {
        self.model = model
        self.log = log
        self.clock = clock
        self.editionDefaults = editionDefaults
        self.infoFeedURLProvider = infoFeedURLProvider
        self.isDevLikeBundle = isDevLikeBundle
        super.init()
    }

    deinit {
        pendingCheckTransitionTask?.cancel()
        checkTimeoutTask?.cancel()
    }

    func show(_ request: SPUUpdatePermissionRequest,
              reply: @escaping @Sendable (SUUpdatePermissionResponse) -> Void) {
#if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["CMUX_UI_TEST_TRIGGER_UPDATE_CHECK"] == "1" || env["CMUX_UI_TEST_AUTO_ALLOW_PERMISSION"] == "1" {
            log.append("auto-allow update permission (ui test)")
            Task { @MainActor in reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)) }
            return
        }
#endif
        // Never show Sparkle's permission UI. cmux always enables scheduled checks and keeps
        // automatic downloads disabled so installs remain user-driven.
        log.append("auto-allow update permission (no UI)")
        Task { @MainActor in reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)) }
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        log.append("show user-initiated update check")
        beginChecking(cancel: cancellation)
    }

    func showUpdateFound(with appcastItem: SUAppcastItem,
                         state: SPUUserUpdateState,
                         reply: @escaping @Sendable (SPUUserUpdateChoice) -> Void) {
        log.append("show update found: \(appcastItem.displayVersionString)")
        let available = UpdateState.UpdateAvailable(appcastItem: appcastItem) { choice in reply(choice) }
        available.reply.onConsumed = { [weak self] reply, choice, source in
            self?.handlePromptReply(reply, choice: choice, source: source)
        }
        setStateAfterMinimumCheckDelay(.updateAvailable(available))
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        // cmux uses Sparkle's UI for release notes links instead.
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {
        // Release notes are handled via link buttons.
    }

    func showUpdateNotFoundWithError(_ error: any Error,
                                     acknowledgement: @escaping () -> Void) {
        log.append("show update not found: \(formatErrorForLog(error))")
        setStateAfterMinimumCheckDelay(.notFound(.init(acknowledgement: acknowledgement)))
    }

    func showUpdaterError(_ error: any Error,
                          acknowledgement: @escaping () -> Void) {
        let details = formatErrorForLog(error)
        log.append("show updater error: \(details)")
        setState(.error(.init(
            error: error,
            retry: { [weak self] in
                self?.model.setState(.idle)
                self?.actionDelegate?.updaterRequestsRetryCheckForUpdates()
            },
            dismiss: { [weak self] in
                self?.model.setState(.idle)
            },
            technicalDetails: details,
            feedURLString: lastFeedURLString
        )))
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        log.append("show download initiated")
        setState(.downloading(.init(
            cancel: { [weak self] in
                cancellation()
                if case .downloading = self?.model.state {
                    self?.model.setState(.idle)
                }
            },
            expectedLength: nil,
            progress: 0)))
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        log.append("download expected length: \(expectedContentLength)")
        guard case let .downloading(downloading) = model.state else {
            return
        }
        setState(.downloading(.init(
            cancel: downloading.cancel,
            expectedLength: expectedContentLength,
            progress: 0)))
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        log.append("download received data: \(length)")
        guard case let .downloading(downloading) = model.state else {
            return
        }
        setState(.downloading(.init(
            cancel: downloading.cancel,
            expectedLength: downloading.expectedLength,
            progress: downloading.progress + length)))
    }

    func showDownloadDidStartExtractingUpdate() {
        log.append("show extraction started")
        setState(.extracting(.init(progress: 0)))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        log.append(String(format: "show extraction progress: %.2f", progress))
        setState(.extracting(.init(progress: progress)))
    }

    func showReady(toInstallAndRelaunch reply: @escaping @Sendable (SPUUserUpdateChoice) -> Void) {
        log.append("show ready to install")
        reply(.install)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        log.append("show installing update")
        setState(.installing(.init(
            retryTerminatingApplication: retryTerminatingApplication,
            dismiss: { [weak self] in
                self?.model.setState(.idle)
            }
        )))
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        log.append("show update installed (relaunched=\(relaunched))")
        setState(.idle)
        acknowledgement()
    }

    func showUpdateInFocus() {
        // No-op; cmux never shows Sparkle dialogs.
    }

    func dismissUpdateInstallation() {
        // This callback has no prompt/session identity. User actions update the model at their
        // causal boundary, and UpdateController reconciles unexpected active-session termination
        // from Sparkle's authoritative cycle-finished callback. Mutating here could only let an old
        // session erase a newer prompt or an accepted install (#8368).
        log.append("dismiss update installation observed (state=\(describe(model.state)); no state mutation)")
    }

    func handlePromptReply(_ reply: UpdatePromptReply,
                           choice: SPUUserUpdateChoice,
                           source: UpdatePromptReplySource) {
        log.append("update prompt reply consumed (choice=\(choice.rawValue), source=\(source.rawValue))")
        guard source == .user, choice == .dismiss || choice == .skip else { return }

        guard case .updateAvailable(let available) = model.state,
              available.reply.id == reply.id else {
            log.append("user prompt reply did not match live prompt; preserving current state")
            return
        }

        // Tell the lifecycle owner only after the structured prompt identity matches. A delayed
        // action from an old prompt must not cancel a newer check or accepted install.
        eventDelegate?.updateDriverUserDidDismissPrompt()
        setState(.idle)
    }

    // MARK: - State transition helpers

    /// Replaces the visible state while first finishing any delayed callback-bearing transition.
    /// Controller paths that supersede a check use this instead of mutating the model directly.
    func replaceActiveState(with replacement: UpdateState) {
        cancelPendingCheckTransition()
        model.replaceActiveState(with: replacement)
    }

    private func beginChecking(cancel: @escaping () -> Void) {
        model.setOverrideState(nil)
        cancelPendingCheckTransition()
        checkTimeoutTask?.cancel()
        checkTimeoutTask = nil
        lastCheckStart = Date()
        applyState(.checking(.init(cancellationHandler: { [weak self] source in
            guard let self else {
                cancel()
                return
            }
            self.log.append("update check cancellation requested (source=\(source))")
            if source == .user {
                self.eventDelegate?.updateDriverUserDidCancelCheck()
            }
            cancel()
            if source == .user, case .checking = self.model.state {
                self.setState(.idle)
            }
        })))
        scheduleCheckTimeout()
    }

    private func setStateAfterMinimumCheckDelay(_ newState: UpdateState) {
        cancelPendingCheckTransition()
        checkTimeoutTask?.cancel()
        checkTimeoutTask = nil

        guard let start = lastCheckStart else {
            lastCheckStart = nil
            applyState(newState)
            return
        }

        let elapsed = Date().timeIntervalSince(start)
        if elapsed >= minimumCheckDuration {
            lastCheckStart = nil
            applyState(newState)
            return
        }

        let delay = minimumCheckDuration - elapsed
        pendingCheckTransitionState = newState
        pendingCheckTransitionTask = Task { @MainActor [weak self] in
            // Bounded, cancellable minimum-display delay via the injected clock.
            try? await self?.clock.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            guard case .checking = self.model.state else {
                guard let pendingState = self.pendingCheckTransitionState else { return }
                self.pendingCheckTransitionState = nil
                self.pendingCheckTransitionTask = nil
                pendingState.finishAsSuperseded()
                return
            }
            self.pendingCheckTransitionState = nil
            self.pendingCheckTransitionTask = nil
            self.lastCheckStart = nil
            self.applyState(newState)
        }
    }

    private func setState(_ newState: UpdateState) {
        cancelPendingCheckTransition()
        checkTimeoutTask?.cancel()
        checkTimeoutTask = nil
        lastCheckStart = nil
        applyState(newState)
    }

    /// Cancels the minimum-display task after causally completing the callback-bearing state it
    /// captured. Without this handoff, cancelling while still visibly checking drops Sparkle's
    /// mandatory update-choice reply and strands its session behind `sessionInProgress`.
    private func cancelPendingCheckTransition() {
        pendingCheckTransitionTask?.cancel()
        pendingCheckTransitionTask = nil
        guard let pendingState = pendingCheckTransitionState else { return }
        pendingCheckTransitionState = nil
        pendingState.finishAsSuperseded()
    }

    private func scheduleCheckTimeout() {
        checkTimeoutTask?.cancel()
        checkTimeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Bounded, cancellable check-timeout deadline via the injected clock.
            try? await self.clock.sleep(for: .seconds(self.checkTimeoutDuration))
            guard !Task.isCancelled else { return }
            guard case .checking = self.model.state else { return }
            self.setState(.notFound(.init(acknowledgement: {})))
        }
    }

    private func applyState(_ newState: UpdateState) {
        model.applyDriverState(newState)
        log.append("state -> \(describe(newState))")
    }

    // MARK: - Feed URL tracking

    /// Returns the last feed URL reported through Sparkle, or resolves the build-time feed URL
    /// without logging or registering test URL protocols when no delegate callback has run yet.
    func resolvedFeedURLString() -> String? {
        if let lastFeedURLString {
            return lastFeedURLString
        }
        return editionFeedURL(UpdateFeedResolver().resolve(infoFeedURL: infoFeedURLProvider()))
    }

    /// The feed this classic reads: its own, or cmux NEXT's for its channel once the person chose
    /// Try cmux NEXT (``EditionPreference``).
    func editionFeedURL(_ resolved: UpdateFeedResolver.Resolution) -> String {
        guard EditionPreference(defaults: editionDefaults).current == EditionPreference.nextValue,
              let next = resolved.channel.nextEditionFeedURL() else { return resolved.url }
        return next
    }

    /// The end of an update cycle: a `next` choice whose cycle read NEXT's feed and found no cmux NEXT
    /// update (`checkFailed` false: none published for this Mac) goes, so classic is never left reading
    /// only NEXT's feed and getting no update at all. A found one keeps it, so a later check offers it
    /// again. A failed cycle (offline, a feed error, a found update that does not download or install)
    /// keeps it too, but only ``EditionPreference/failedChecksAllowed`` times: then classic reads its own
    /// feed again. Finding the update does not start that count over: every background check finds it,
    /// also when its download is gone.
    func settleEditionChoice(checkFailed: Bool) {
        defer { nextUpdateFoundThisCycle = false }
        let choice = EditionPreference(defaults: editionDefaults)
        guard choice.current == EditionPreference.nextValue else { return }
        if nextUpdateFoundThisCycle, !checkFailed { return }
        if checkFailed, choice.failedChecks + 1 < EditionPreference.failedChecksAllowed {
            choice.recordFailedChecks(choice.failedChecks + 1)
            return
        }
        choice.set(nil)
        log.append("edition: no cmux NEXT update to install; back to this classic's own feed")
    }

    /// While the person chose classic (NEXT's Switch to cmux classic), the newest classic item of
    /// `versions` (display versions, Sparkle's filtered top-level items) by index, so a feed that
    /// also lists cmux NEXT never updates classic back into it: nil lets Sparkle pick (no choice,
    /// or nothing but classic items), `.some(nil)` means no item is valid.
    func classicPick(_ versions: [String], newer: (Int, Int) -> Bool) -> Int?? {
        guard EditionPreference(defaults: editionDefaults).current == EditionPreference.classicValue else { return nil }
        let classic = versions.indices.filter { EditionPreference.isClassic(displayVersion: versions[$0]) }
        guard classic.count != versions.count else { return nil }
        return .some(classic.reduce(nil as Int?) { best, index in best.map { newer(index, $0) ? index : $0 } ?? index })
    }

    func recordFeedURLString(_ feedURLString: String, usedFallback: Bool) {
        if lastFeedURLString == feedURLString {
            return
        }
        lastFeedURLString = feedURLString
        let suffix = usedFallback ? " (fallback)" : ""
        log.append("feed url resolved\(suffix): \(feedURLString)")
    }

    func formatErrorForLog(_ error: any Error) -> String {
        let nsError = error as NSError
        var parts: [String] = ["\(nsError.domain)(\(nsError.code))"]
        if !nsError.localizedDescription.isEmpty {
            parts.append(nsError.localizedDescription)
        }
        if let url = nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            parts.append("url=\(url.absoluteString)")
        } else if let urlString = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String {
            parts.append("url=\(urlString)")
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            let detail = "\(underlying.domain)(\(underlying.code)) \(underlying.localizedDescription)"
            parts.append("underlying=\(detail)")
        }
        if let feed = lastFeedURLString {
            parts.append("feed=\(feed)")
        }
        return parts.joined(separator: " | ")
    }

    private func describe(_ state: UpdateState) -> String {
        switch state {
        case .idle:
            return "idle"
        case .permissionRequest:
            return "permissionRequest"
        case .preparingCheck:
            return "preparingCheck"
        case .checking:
            return "checking"
        case .updateAvailable(let update):
            return "updateAvailable(\(update.appcastItem.displayVersionString))"
        case .notFound:
            return "notFound"
        case .error(let err):
            return "error(\(err.error.localizedDescription))"
        case .startingDownload:
            return "startingDownload"
        case .downloading(let download):
            if let expected = download.expectedLength, expected > 0 {
                let percent = Double(download.progress) / Double(expected) * 100
                return String(format: "downloading(%.0f%%)", percent)
            }
            return "downloading"
        case .extracting(let extracting):
            return String(format: "extracting(%.0f%%)", extracting.progress * 100)
        case .installing(let installing):
            return "installing(auto=\(installing.isAutoUpdate))"
        }
    }
}
