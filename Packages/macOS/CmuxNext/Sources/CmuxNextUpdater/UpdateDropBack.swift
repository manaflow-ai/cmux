import AppKit
import CmuxNextCompat
import CmuxNextWakeups
public import Foundation
import os
import Security

nonisolated private let updateDropBackLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "updater.dropback")

/// Drop back to a previous build: the one path every entrypoint takes (the Updated card's Go back,
/// palette and app menu "Go Back to the Previous Build…", `cmux settings rollback-update --confirm`,
/// `app call updates.rollback`, `cmux nightly install previous`, and offers such as the pulled-build
/// banner). Its own type, not an `UpdaterService` extension, so the updater does not grow.
///
/// Leo (2026-11-11): "reverting the app to previous nightly is really slow/doesn't work very well
/// sometimes?". The build this Mac updated from is kept (cloned) when the update stages, with a
/// record of its team and the stores it reads (``KeptRecord``), so going back reads no network and
/// checks no whole bundle at the click: it reads the kept list, asks the running cmux-tui which
/// store formats it holds, swaps the bundles and relaunches once with every session.
@MainActor
public struct UpdateDropBack {
    public let updater: UpdaterService

    public init(_ updater: UpdaterService) {
        self.updater = updater
    }

    /// Rolls back to `build` (nil: the previous build, ``RollbackDecision/previous(kept:running:)``).
    /// With `checkOnly` it only answers whether the rollback would run. A refusal throws
    /// ``RollbackRefusal`` (its `message` is what the user reads); otherwise the bundles swap, the
    /// build left behind is no longer offered, and the app relaunches into the kept build with every
    /// session kept.
    @discardableResult
    public func run(to build: String? = nil, checkOnly: Bool = false, stateDirectories: [URL?], picksBuild: Bool = true) async throws -> KeptVersion {
        if checkOnly {
            let inputs = await updater.rollbackInputs(to: build, stateDirectories: stateDirectories)
            return try updater.rollbackDecision(to: build, inputs: inputs).get()
        }
        // One switch at a time, from any entry point (the card, the palette, the CLI).
        guard !updater.switchRunning else { throw RollbackRefusal.busy }
        updater.switchRunning = true
        defer { updater.switchRunning = false }
        return try await runClaimed(to: build, stateDirectories: stateDirectories, picksBuild: picksBuild)
    }

    /// ``run(to:checkOnly:stateDirectories:)`` once the caller holds ``UpdaterService/switchRunning``
    /// (``UpdaterService/switchToBuild(_:)`` holds it from before its download). Each step shows on
    /// the sidebar's notice card (``UpdaterService/revert``) and on the Channels card's pressed
    /// button (``UpdaterService/buildSwitchProgress``).
    func runClaimed(to build: String?, stateDirectories: [URL?], picksBuild: Bool = true) async throws -> KeptVersion {
        Self.mark("revert.clicked")
        let started = ContinuousClock.now
        updater.revert = RevertProgress(step: .checking, target: build)
        updater.buildSwitchProgress = BuildSwitchProgress(build: build ?? "", stage: .stores)
        do {
            let inputs = await updater.rollbackInputs(to: build, stateDirectories: stateDirectories)
            Self.mark("revert.inputs_read")
            updater.log.append("rollback: checked \(build ?? "the previous build") in \(started.duration(to: .now))")
            let swapped = try await updater.swapForRollback(to: build, inputs: inputs, picksBuild: picksBuild)
            try await restart(into: swapped)
            return swapped.target
        } catch {
            updater.buildSwitchProgress = nil
            updater.revert = RevertProgress(step: .failed, target: build, failure: message(error))
            throw error
        }
    }

    /// The kept build is in place: one relaunch, with every session. The quit takes the windows off
    /// the screen at once. It does not hand the agent daemon over (``UpdaterService/relaunchesIntoUpdate``
    /// stays false): Restart to Update prepares that handoff while the update stages, a rollback has
    /// nothing staged, and starting it at the click cost 3.9 s of the quit (update harness, cmux20,
    /// 2026-11-11); the running daemon keeps every agent and the kept build reconnects to it. A helper
    /// that cannot start leaves cmux running and says how to finish (the next launch opens the
    /// picked build: the bundles are already swapped).
    ///
    /// A quit the person refuses (a quit dialog's Cancel; cmux#41013 review F3) stops the helper,
    /// puts the running build back in place and the windows back on screen: cmux runs on as
    /// before the click.
    private func restart(into swapped: RollbackSwapped) async throws {
        let target = swapped.target
        let label = RevertTarget(kept: target).label
        updater.revert = RevertProgress(step: .restarting, target: target.build, label: label)
        updater.buildSwitchProgress = BuildSwitchProgress(build: target.build, stage: .restart)
        guard let helper = await Self.relaunchHelper(Bundle.main.bundleURL) else {
            updater.log.append("rollback: the relaunch helper did not start; \(target.build) opens on the next launch")
            throw RollbackRefusal.relaunchFailed(target)
        }
        let updater = updater
        updater.rollbackQuitPending = true
        updater.onNextQuitRefused?({
            updater.rollbackQuitPending = false
            // Our own helper, by its handle: it ends before it opens anything.
            if helper.isRunning { helper.terminate() }
            updater.installAbandoned?()
            updater.buildSwitchProgress = nil
            // task-owner: the swap back, on the files lane; it ends by itself and shows on the card.
            Task {
                if await updater.undoRollbackSwap(swapped) {
                    updater.revert = nil
                } else {
                    updater.revert = RevertProgress(step: .failed, target: target.build,
                                                    failure: RollbackRefusal.relaunchFailed(target).message)
                }
            }
        })
        updater.willRelaunch?()
        updater.hidesForRelaunch?()
        NSApplication.terminateFromRunLoop()
    }

    /// Go back one build, the Updated card's and the menu's action: the kept build this Mac came
    /// from, at once; with none kept (an update from before keeping, or a kept copy removed), the
    /// newest earlier build the feed still offers, downloaded and checked first. Nil when it runs
    /// (the app quits), else what the person reads.
    public func goBack(stateDirectories: [URL?]) async -> String? {
        do {
            try await run(stateDirectories: stateDirectories)
            return nil
        } catch RollbackRefusal.nothingKept, RollbackRefusal.nothingOlder {
            // Nothing kept to go back to: the feed's previous build, through the Switch's download.
            guard let target = await updater.previousOfferedBuild() else {
                let why = UpdaterStrings.rollbackNothingKept
                updater.revert = RevertProgress(step: .failed, failure: why)
                return why
            }
            updater.log.append("go back: nothing kept older than \(updater.identity.build); downloading \(target)")
            return await updater.switchToBuild(target)
        } catch {
            return message(error)
        }
    }

    /// ``run(to:checkOnly:stateDirectories:)`` for an action: nil when it ran, else what the
    /// user reads (a refusal's message, or the swap's error). `picksBuild` false (the install
    /// check's automatic rollback) leaves no pick, so the next newer build installs as set.
    public func failure(to build: String?, stateDirectories: [URL?], claimed: Bool = false, picksBuild: Bool = true) async -> String? {
        if build == nil, !claimed, picksBuild { return await goBack(stateDirectories: stateDirectories) }
        do {
            if claimed {
                try await runClaimed(to: build, stateDirectories: stateDirectories, picksBuild: picksBuild)
            } else {
                try await run(to: build, stateDirectories: stateDirectories, picksBuild: picksBuild)
            }
            return nil
        } catch {
            return message(error)
        }
    }

    /// What the person reads when a rollback fails: a refusal's own message, else the error in plain
    /// words (``UpdateFailureText``), with the raw error in the update log.
    func message(_ error: any Error) -> String {
        if let refusal = error as? RollbackRefusal { return refusal.message }
        updater.log.append("rollback failed: \(String(describing: error))")
        return UpdateFailureText.plain(error)
    }

    /// The update harness's timeline (DEV harness copies only; a no-op everywhere else).
    nonisolated static func mark(_ name: String) {
        #if DEBUG || CMUX_BENCH_HOOKS
        UpdateHarness.mark(name)
        #endif
    }

    /// Starts the helper that reopens `app` once this process exits, then quits (the relaunch
    /// hook already recorded "keep sessions"). `failed` runs, on the main actor, when the helper
    /// could not start: nothing would reopen cmux, so it does not quit.
    public static func relaunchAfterExit(_ app: URL, failed: @escaping @MainActor () -> Void = {}) {
        // task-owner: one spawn, then the quit; ends with the app.
        Task { @MainActor in
            guard await relaunchHelper(app) != nil else {
                updateDropBackLogger.error("could not start the relaunch helper; quit cmux to finish the switch")
                failed()
                return
            }
            NSApplication.terminateFromRunLoop()
        }
    }

    /// ``relaunchAfterExit(_:)``'s helper, running; nil when it could not start.
    static func relaunchHelper(_ app: URL) async -> Process? {
        let command = RollbackSwap.relaunchCommand(pid: ProcessInfo.processInfo.processIdentifier, app: app)
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: command[0])
        helper.arguments = Array(command.dropFirst())
        do { try await ProcessLauncher(label: "com.cmuxterm.next.relaunch", priority: .userBlocking).launched(helper) } catch { return nil }
        mark("revert.relaunch_helper")
        return helper
    }

    /// The Developer ID team of a valid signed bundle, every file checked, else nil (a kept build
    /// with no record, a download).
    nonisolated static func signingTeam(of bundle: URL) -> String? {
        team(of: bundle, flags: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    }

    /// The team of a kept bundle whose record names it: its executable and Info.plist are checked,
    /// not each resource again (the full check ran when it was kept, and the record's fingerprint
    /// says its signature files have not changed since).
    nonisolated static func quickSigningTeam(of bundle: URL) -> String? {
        team(of: bundle, flags: kSecCSDoNotValidateResources)
    }

    /// The running app's own team: the kernel checked its code when it started, so no file is read
    /// again. Read once.
    nonisolated static let runningTeam: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return teamIdentifier(staticCode)
    }()

    nonisolated private static func team(of bundle: URL, flags: UInt32) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), nil) == errSecSuccess
        else { return nil }
        return teamIdentifier(code)
    }

    nonisolated private static func teamIdentifier(_ code: SecStaticCode) -> String? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
        else { return nil }
        let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        #if DEBUG || CMUX_BENCH_HOOKS
        // The update harness signs its copies ad hoc (no team): one name stands for that, so its
        // rollback runs the release path (harness copies only: a DEV bundle on a loopback feed).
        if team == nil, UpdateHarness.current != nil { return UpdateHarness.adHocTeam }
        #endif
        return team
    }
}
