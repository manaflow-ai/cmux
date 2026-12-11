import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import Foundation

extension CEFRuntime {
    /// Prepares cmux's own Safe Storage item, takes the profile root from its owner and does what the owner planned
    /// (a migration in a snapshot moves its data to the key this Chromium will use, ``CEFKeyTagMigration``), before
    /// `CefInitialize` (``CEFProfileLifecycle/profileStep(identity:frameworkDirectory:item:switches:useMockKeychain:keychain:ephemeralRoot:productDirName:applicationSupport:)``):
    /// never a prompt, no keychain read in a build on the mock keychain or memory-only stores.
    func beginKeychainStep(layout: CEFRuntimeLayout?, environment: [String: String]) -> Task<CEFProfileStep, Never> {
        let bundle = Bundle.main.bundleIdentifier
        let item = CEFKeychainItem.forApplication(bundleIdentifier: bundle)
        let switches = CEFSwitches.current(forkAPIVersion: 0, bundleIdentifier: bundle, environment: environment)
        let (identity, loginKeychain) = (CEFProfileLifecycle.Identity.current(root: storage.root), stores.loginKeychain)
        let framework = layout?.frameworkDirectory
        let task = Task.detached(priority: .userInitiated) { () -> CEFProfileStep in
            CEFProfileLifecycle.profileStep(identity: identity, frameworkDirectory: framework, item: item, switches: switches.arguments,
                                   useMockKeychain: switches.useMockKeychain,
                                   keychain: loginKeychain.map { CEFLoginKeychainAccess(loginKeychain: $0) })
        }
        keychainTask = task
        return task
    }

    /// Gives Chromium cmux's own keychain item (`setKeychainItem`, the shim's `cmux_shim_set_keychain_item`) and
    /// returns whether it took it. Chromium never reads the real keychain without it: when the shim or fork has no
    /// such call, or refuses the item, `switches` turns to the mock keychain, because the shared default item is
    /// another app's whenever another Chromium made it first, and reading it shows macOS's keychain prompt. A build
    /// already on the mock keychain (development bundles) sets nothing.
    nonisolated static func applyKeychainItem(
        _ item: CEFKeychainItem, to switches: inout CEFSwitches,
        set: (@convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32)?
    ) -> Bool {
        guard !switches.useMockKeychain else { return false }
        let accepted = !CEFKeychainItem.isShared(service: item.service, account: item.account)
            && set.map { set in item.service.withCString { service in item.account.withCString { set(service, $0) } } } == 1
        if !accepted { switches.useMockKeychain = true }
        return accepted
    }

    /// Turns `switches` to the mock keychain when the keychain step found no keychain (``CEFKeychainMigration/Outcome/noKeychain``)
    /// and returns whether it did. Chromium's first `SecItemAdd` there shows "Keychain Not Found" (Cancel, Help, Reset To
    /// Defaults) and waits for a person: on a fleet Mac running a throwaway copy in a fresh `HOME`, nobody ever answers.
    nonisolated static func applyNoKeychain(_ outcome: CEFKeychainMigration.Outcome?, to switches: inout CEFSwitches) -> Bool {
        guard outcome == .noKeychain, !switches.useMockKeychain else { return false }
        switches.useMockKeychain = true
        return true
    }

    /// Commits every profile's cookie store (`cmux_shim_flush_cookie_stores`) and waits, with the
    /// main thread free and CEF pumped, for Chromium's answer or `limit`.
    /// `reason` names the flush policy's event (`quit`, `sleep`, `periodic`, ...).
    func flushCookieStores(_ shim: CEFShimLibrary, limit: Duration, reason: String = "quit") async {
        let started = ContinuousClock.now
        do {
            let reply = try await engineReply(label: "cookie flush", timeout: limit) { shim.flushCookieStores($0) }
            logger.notice("CEF cookie stores flushed (\(reason, privacy: .public)): \(reply.value, privacy: .public) in \(ContinuousClock.now - started, privacy: .public)")
        } catch {
            logger.error("CEF cookie flush (\(reason, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Takes the step's decision before `CefInitialize`: cmux's own item's outcome, and the root Chromium gets (a
    /// downgrade copy, or a throwaway root while another instance holds the real one).
    func adopt(profileStep step: CEFProfileStep) {
        if let outcome = step.keychain {
            keychainOutcome = outcome
            logger.notice("keychain item: \(String(describing: outcome), privacy: .public)")
        }
        guard state != .ready, profileSession.launch == nil else { return }
        profileSession.owner = step.owner
        profileSession.launch = step.launch
        profileSession.pendingNotice = step.launch.notice
        // The step made the folder off the main thread (a copy: Rust; a throwaway root: `profileStep`).
        if step.launch.chromiumRoot.standardizedFileURL != storage.root.standardizedFileURL {
            storage = CEFProfileStorage(root: step.launch.chromiumRoot)
        }
    }

    /// The step's switches: encryption unavailable (the key changed), or no keychain at all (a throwaway root).
    static func apply(_ launch: CEFProfileLaunch?, to switches: inout CEFSwitches) {
        guard let launch else { return }
        if launch.encryptionUnavailable || launch.mockKeychain { switches.useMockKeychain = true }
        switches.encryptionUnavailable = launch.encryptionUnavailable
        // A copy is not `GetDefaultUserDataDirectory()`: Chromium 159 would pick `v11` there and drop every `v10` row of
        // the copy, so it keeps the original's key (`CEFSafeStorageKeyTag.active`).
        if launch.mode == .downgradeCopy {
            switches.extraSwitches.append("disable-features=" + CEFSafeStorageKeyTag.userDataDirProtection)
        }
    }

    /// Flushes every cookie store when the owner's policy says `event` calls for it (``CEFProfileOwner/flushDue(_:since:)``),
    /// then asks the detector once more. False when no flush ran.
    @discardableResult
    func flushCookies(for event: CEFProfileLifecycle.FlushEvent) async -> Bool {
        guard state == .ready, shutdownSequence == nil, let shim else { return false }
        let since = profileSession.lastFlush.map { ContinuousClock.now - $0 }
        guard CEFProfileOwner.flushDue(event, since: since) else { return false }
        profileSession.lastFlush = .now
        await flushCookieStores(shim, limit: Self.cookieFlushLimit, reason: "\(event)")
        checkCookieDrop()
        return true
    }

    /// After a flush: the detector compares what Chromium kept with the last clean close (off the main thread, at most
    /// one report a launch).
    func checkCookieDrop() {
        guard let owner = profileSession.owner, !profileSession.reportedDrop, profileSession.launch?.mode == .normal else { return }
        let root = storage.root
        // task-owner: one detached read of the cookie files; reports back on the main actor.
        Task { [weak self] in
            // Counts are nil while Chromium holds a store busy: the drop check then waits for the next flush, but the
            // call still runs, because the first check after open is what ends a migration (Chromium loaded its stores,
            // so its own schema migration is past).
            let found = await Task.detached(priority: .utility) { () -> BrowserProfileCookieDrop? in
                owner.checkAfterOpen(counts: CEFProfileLifecycle.persistentCookieCounts(root: root) ?? [:])
                    .flatMap(BrowserProfileCookieDrop.init(detector:))
            }.value
            guard let self, let drop = found else { return }
            report(drop)
        }
    }

    /// The detector's drop, once a launch: the local log, and crash reporting's browser failures (the App's
    /// `onEngineFailure`) with the engine's versions.
    func report(_ drop: BrowserProfileCookieDrop) {
        guard !profileSession.reportedDrop else { return }
        profileSession.reportedDrop = true
        CEFProfileLifecycle.logger.error("\(BrowserProfileCookieDrop.eventName, privacy: .public) before=\(drop.before, privacy: .public) after=\(drop.after, privacy: .public) app=\(drop.fromAppVersion, privacy: .public)->\(drop.toAppVersion, privacy: .public) chromium=\(drop.fromChromiumMajor, privacy: .public)->\(drop.toChromiumMajor, privacy: .public) key_tag_changed=\(drop.keyTagChanged, privacy: .public)")
        failureReports.noteProfileCookieDrop(drop.failure, runtime: self)
    }

    /// Clear Browsing Data cleared `profile`'s cookies for all time: a drop from here is the person's, not a wipe.
    func recordCookieClear(_ profile: BrowserProfileID) {
        guard let owner = profileSession.owner else { return }
        let folder = storage.cachePath(for: profile).lastPathComponent
        // task-owner: one detached stamp write.
        Task.detached(priority: .utility) { owner.recordClear(profileFolder: folder) }
    }

    /// At quit, after the last flush: the clean-close stamp and the lock released; a throwaway root is removed.
    func closeProfile() async {
        let session = profileSession
        guard let owner = session.owner else { return }
        session.owner = nil
        session.stopFlushes()
        let root = storage.root, mode = session.launch?.mode, checked = session.reportedDrop
        let found = await Task.detached(priority: .userInitiated) { () -> BrowserProfileCookieDrop? in
            if mode == .heldElsewhere {
                // This process never held the root: nothing to close; the throwaway root goes.
                try? FileManager.checked.removeItem(at: root.deletingLastPathComponent())
                return nil
            }
            // Only a root Chromium ran on with its key has counts for the stamp (a copy or a keyless root keeps the
            // stamp as it was: Rust writes counts only for `normal`).
            let counts = mode == .normal ? CEFProfileLifecycle.persistentCookieCounts(root: root) : nil
            // The stores are closed or flushed now: the detector's last chance this launch, before the stamp moves on.
            let found = mode == .normal && !checked ? counts.flatMap { owner.checkAfterOpen(counts: $0) }.flatMap(BrowserProfileCookieDrop.init(detector:)) : nil
            let closed = owner.close(counts: counts)
            if let error = closed.error { CEFProfileLifecycle.logger.error("profile close: \(error, privacy: .public)") }
            return found
        }.value
        if let drop = found { report(drop) }
    }
}

nonisolated extension CEFSwitches {
    /// The fork's switch (with `use-mock-keychain`) that makes every Safe Storage key read fail (`cef_cmux.h`, API 25).
    static let mockKeychainUnavailable = "cmux-mock-keychain-unavailable"
}

/// The profile root's owner while Chromium runs, and the flush policy's events: sleep, resign active and every five
/// minutes (quit and an update relaunch flush in `CEFRuntime.shutdown`).
@MainActor
final class CEFProfileSession {
    var owner: CEFProfileOwner?
    var launch: CEFProfileLaunch?
    /// The line the first browser tab shows (`CEFRuntime.register`), once.
    var pendingNotice: String?
    var lastFlush: ContinuousClock.Instant?
    var reportedDrop = false

    private var observers: [MainActorObservation] = []
    private var periodic: DemandTimer?
    /// How often the periodic event fires (Rust's policy decides whether it flushes).
    static let period: Duration = .seconds(300)

    /// The notice, once.
    func takeNotice() -> String? {
        defer { pendingNotice = nil }
        return pendingNotice
    }

    /// From Chromium ready on: each event asks `runtime` to flush.
    func startFlushes(runtime: CEFRuntime, workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
                      app: NotificationCenter = .default, clock: any Clock<Duration> = ContinuousClock()) {
        guard observers.isEmpty else { return }
        let events: [(NotificationCenter, Notification.Name, CEFProfileLifecycle.FlushEvent)] = [
            (workspace, NSWorkspace.willSleepNotification, .sleep),
            (app, NSApplication.didResignActiveNotification, .appResignActive),
        ]
        observers = events.map { center, name, event in
            MainActorObservation(name, center: center) { [weak runtime] in
                // task-owner: one flush, bounded by CEFRuntime.cookieFlushLimit.
                Task { await runtime?.flushCookies(for: event) }
            }
        }
        let timer = DemandTimer(owner: "cef.profile.flush", clock: clock, early: .seconds(60))
        periodic = timer
        schedulePeriodic(runtime: runtime)
    }

    private func schedulePeriodic(runtime: CEFRuntime) {
        periodic?.schedule(after: Self.period) { @MainActor [weak self, weak runtime] in
            guard let self, let runtime, self.periodic != nil else { return }
            await runtime.flushCookies(for: .periodic)
            schedulePeriodic(runtime: runtime)
        }
    }

    func stopFlushes() {
        observers = []
        periodic?.cancel()
        periodic = nil
    }
}
