import AppKit
public import CmuxNextPages
import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextSettings
import CmuxNextWakeups
import CmuxUpdater
public import Foundation
import os

/// The shared choice Classic reads after NEXT replaces it in place.
private enum ClassicEditionPreference {
    static let key = "cmux.edition.preferred"
    static let classic = "classic"
}

/// What Switch to cmux Classic did.
public enum ClassicSwitchOutcome: Equatable, Sendable {
    /// Classic is in place and the app quits into it.
    case quitting
    /// The person answered Cancel in the confirmation.
    case cancelled
    /// It did not run; what the person reads.
    case refused(String)
}

/// Settings > Updates: Switch to cmux Classic. cmux NEXT took Classic's place (same bundle id, same feed),
/// so going back is the inverse of that update: Classic's last build (``ClassicRelease``) is downloaded,
/// checked against its pinned digest and this app's Developer ID team, and swapped in where this app is.
/// The running NEXT build is kept (``KeptVersionStore``) so a refused quit can put it back, and the app
/// quits ending its terminals and agents but keeping its windows and workspaces, which come back if the
/// person updates to NEXT again. Classic reads only its own files, which NEXT never changed, so it reopens
/// as it was when it updated; a later update to NEXT brings over only the workspaces Classic made since.
extension UpdaterService {
    /// The dialog's Switch button.
    public static let classicSwitchButtonID = "switch"

    /// The row Settings > Updates shows (`cmux.settings.app_update.classic`): null when this app did not
    /// replace Classic, else the texts and `refusal` (null when the switch would run).
    public func classicPageJSON() -> JSONValue {
        guard ClassicRelease.listed(for: identity) else { return .null }
        let release = ClassicRelease.offered(to: identity) ?? ClassicRelease.latest()
        let refusal = classicRefusal().map(JSONValue.string) ?? .null
        let values: [String: JSONValue] = [
            "version": .string(release.version),
            "title": .string(UpdaterStrings.classicTitle),
            "detail": .string(UpdaterStrings.classicDetail(release.version)),
            "action": .string(UpdaterStrings.classicAction),
            "refusal": refusal,
        ]
        return .object(values)
    }

    /// Why Switch to cmux Classic would not run now, or nil.
    func classicRefusal() -> String? {
        guard ClassicRelease.offered(to: identity) != nil, switchesBuilds else { return UpdaterStrings.channelsSwitchUnavailable }
        return nil
    }

    /// Asks, downloads and checks Classic, swaps it in and quits into it.
    public func switchToClassic() async -> ClassicSwitchOutcome {
        if let refusal = classicRefusal() { return .refused(refusal) }
        guard let release = ClassicRelease.offered(to: identity) else { return .refused(UpdaterStrings.channelsSwitchUnavailable) }
        // Its own quit still pending counts as running: a second switch would keep Classic as the NEXT build.
        guard !switchRunning, !rollbackQuitPending else { return .refused(RollbackRefusal.busy.message) }
        switchRunning = true
        defer { switchRunning = false }
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        let answer = await CmuxDialogCenter.shared.present(Self.classicSwitchDialog(release), in: window.map(CmuxDialogScope.window) ?? .app)
        guard answer.button == Self.classicSwitchButtonID else { return .cancelled }
        log.append("classic: switching \(identity.build) -> Classic \(release.version) (\(release.build))")
        // A staged NEXT update would install as the quit ends and relaunch forward, over Classic.
        if let staged = stagedBuild(), !staged.isEmpty {
            guard cancelStagedUpdate() else { return .refused(UpdaterStrings.classicFailed) }
            log.append("classic: cancelled the staged update \(staged)")
        }
        guard await awaitRunningKeep(limit: .seconds(20)) else { return .refused(RunningKeepBusy(build: identity.build).description) }
        // While the download and swap run the running build counts as kept (the swap keeps it), so no keep a newly
        // staged update starts clones the bundle the swap puts Classic in place of (as ``swapForRollback`` does).
        let keepBefore = keptRunningBuild
        keptRunningBuild = .kept
        let label = UpdaterStrings.classicLabel(release.version)
        buildSwitchProgress = BuildSwitchProgress(build: release.build, stage: .download)
        revert = RevertProgress(step: .downloading, target: release.version, label: label)
        let swapped: ClassicSwap
        do {
            swapped = try await downloadAndSwapClassic(release)
        } catch {
            log.append("classic: did not switch: \(error)")
            keptRunningBuild = keepBefore
            buildSwitchProgress = nil
            revert = RevertProgress(step: .failed, target: release.version, label: label, failure: UpdaterStrings.classicFailed)
            return .refused(UpdaterStrings.classicFailed)
        }
        return await quitIntoClassic(swapped, release: release)
    }

    /// The confirmation: what goes and what stays.
    static func classicSwitchDialog(_ release: ClassicRelease) -> CmuxDialogSpec {
        CmuxDialogSpec(usesTransientMaterial: false,
                       title: UpdaterStrings.classicDialogTitle,
                       lines: [UpdaterStrings.classicDialogDownload(release.version), UpdaterStrings.classicDialogSessions,
                               UpdaterStrings.classicDialogReturn],
                       buttons: [.cancel(UpdaterStrings.classicDialogCancel),
                                 CmuxDialogButton(id: classicSwitchButtonID, title: UpdaterStrings.classicAction, role: .default)],
                       identifier: "cmux.updates.switch-to-classic")
    }

    /// The download, its checks and the swap, off the main actor. Throws without changing the app when
    /// any step fails.
    private func downloadAndSwapClassic(_ release: ClassicRelease) async throws -> ClassicSwap {
        let label = UpdaterStrings.classicLabel(release.version)
        guard let bundleIdentifier = identity.bundleIdentifier, let team = UpdateDropBack.runningTeam else {
            throw ClassicSwitchError("this app is not signed")
        }
        let delivery = MainDelivery()
        let progress: @Sendable (BuildSwitchProgress) -> Void = { [self] step in
            delivery.run { [self] in
                guard let current = buildSwitchProgress, current.stage.order <= step.stage.order else { return }
                buildSwitchProgress = step
                revert = step.stage == .download ? RevertProgress(step: .downloading, target: release.version, label: label, fraction: step.fraction)
                    : RevertProgress(step: .verifying, target: release.version, label: label)
            }
        }
        let staged = try await ClassicDownload(bundleIdentifier: bundleIdentifier, teamID: team, progress: progress)
            .stage(release, beside: Bundle.main.bundleURL)
        revert = RevertProgress(step: .swapping, target: release.version, label: label)
        let current = Bundle.main.bundleURL, build = identity.build, store = keptVersions
        let previousEdition = defaults.string(forKey: ClassicEditionPreference.key)
        let limit = max(1, preferences.keepPreviousVersions), record = runningRecord()
        try await work.run(.userVisible, mayBlock: .files) {
            try ClassicSwap.perform(current: current, staged: staged, runningBuild: build, store: store, limit: limit, record: record)
        }
        // Classic installs a found update by itself only with its automatic install on: off, so it offers
        // NEXT again on its update pill instead of reinstalling it at its next quit.
        let automatic = defaults.object(forKey: Self.classicAutomaticInstallKey) as? Bool
        defaults.set(false, forKey: Self.classicAutomaticInstallKey)
        // Classic and NEXT share this defaults domain. Record the choice only after the
        // checked app is in place, so a failed download or swap cannot strand the user.
        defaults.set(ClassicEditionPreference.classic, forKey: ClassicEditionPreference.key)
        return ClassicSwap(current: current, runningBuild: build, automaticInstall: automatic,
                           previousEdition: previousEdition)
    }

    /// Sparkle's automatic install, as Classic reads it from the defaults both apps share.
    nonisolated static let classicAutomaticInstallKey = "SUAutomaticallyUpdate"

    /// Classic is in place: one quit, then the helper opens it. A refused quit puts NEXT back.
    private func quitIntoClassic(_ swapped: ClassicSwap, release: ClassicRelease) async -> ClassicSwitchOutcome {
        revert = RevertProgress(step: .restarting, target: release.version, label: UpdaterStrings.classicLabel(release.version))
        buildSwitchProgress = BuildSwitchProgress(build: release.build, stage: .restart)
        guard let helper = await UpdateDropBack.relaunchHelper(swapped.current) else {
            log.append("classic: the relaunch helper did not start; Classic opens on the next launch")
            buildSwitchProgress = nil
            revert = nil
            return .refused(UpdaterStrings.classicReopen)
        }
        rollbackQuitPending = true
        onNextQuitRefused?({ [weak self] in
            guard let self else { return }
            rollbackQuitPending = false
            relaunchEndsSessions = false
            if helper.isRunning { helper.terminate() }
            installAbandoned?()
            buildSwitchProgress = nil
            // task-owner: the swap back, on the files lane; it ends by itself and shows on the card.
            Task { await self.undoClassicSwap(swapped) }
        })
        relaunchEndsSessions = true
        willRelaunch?()
        hidesForRelaunch?()
        NSApplication.terminateFromRunLoop()
        return .quitting
    }

    /// The quit was refused: NEXT goes back in place and Classic's automatic install back to what it was.
    private func undoClassicSwap(_ swapped: ClassicSwap) async {
        let store = keptVersions
        do {
            try await work.run(.userVisible, mayBlock: .files) {
                try ClassicSwap.undo(current: swapped.current, runningBuild: swapped.runningBuild, store: store)
            }
        } catch {
            log.append("classic: the quit was refused, and \(swapped.runningBuild) could not be put back: \(error); Classic opens on the next launch")
            revert = RevertProgress(step: .failed, failure: UpdaterStrings.classicReopen)
            return
        }
        if let automatic = swapped.automaticInstall {
            defaults.set(automatic, forKey: Self.classicAutomaticInstallKey)
        } else {
            defaults.removeObject(forKey: Self.classicAutomaticInstallKey)
        }
        if let previousEdition = swapped.previousEdition {
            defaults.set(previousEdition, forKey: ClassicEditionPreference.key)
        } else {
            defaults.removeObject(forKey: ClassicEditionPreference.key)
        }
        revert = nil
        log.append("classic: the quit was refused; \(swapped.runningBuild) is back in place")
    }
}

/// A step of the Classic switch failed; the log keeps the reason, the person reads ``UpdaterStrings/classicFailed``.
struct ClassicSwitchError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Downloads Classic's disk image, checks its digest before opening it, then its app's bundle id, build and
/// Developer ID team, and copies the app beside the running one under a hidden name.
nonisolated struct ClassicDownload: Sendable {
    var bundleIdentifier: String
    var teamID: String
    var downloader: any AppChannelDownloading = URLSessionAppChannelDownloader()
    var mounter: any DiskImageMounting = HdiutilDiskImageMounter()
    var inspector: any AppSignatureInspecting = SecurityAppSignatureInspector()
    var temporaryDirectory: URL = FileManager.default.temporaryDirectory
    var progress: @Sendable (BuildSwitchProgress) -> Void = { _ in }

    /// The name Classic's copy has beside the running app until the swap: `.cmux-classic-<uuid>-<App>.app`.
    static let stagedPrefix = ".cmux-classic-"

    /// The checked copy of Classic beside `current`.
    @concurrent
    func stage(_ release: ClassicRelease, beside current: URL) async throws -> URL {
        let files = FileManager.checked
        let work = temporaryDirectory.appending(path: "cmux-classic-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: work) }
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        let image = work.appending(path: release.diskImage.lastPathComponent)
        // One step per whole percent: the card redraws a hundred times, not once per packet.
        let reported = OSAllocatedUnfairLock(initialState: -1)
        try await downloader.download(from: release.diskImage, to: image) { [progress] fraction in
            let percent = fraction.map { Int(($0 * 100).rounded(.down)) } ?? -1
            guard reported.withLock({ last in defer { last = percent }; return last != percent }) else { return }
            progress(BuildSwitchProgress(build: release.build, stage: .download, fraction: fraction))
        }
        progress(BuildSwitchProgress(build: release.build, stage: .verify))
        // Before the mount: hdiutil never opens an image that is not the pinned one.
        try Self.check(image, against: release)
        let volume = try await mounter.attach(image)
        let staged = current.deletingLastPathComponent()
            .appending(path: "\(Self.stagedPrefix)\(UUID().uuidString)-\(current.lastPathComponent)", directoryHint: .isDirectory)
        do {
            let app = try checkedApp(in: volume, release: release)
            try FileManager.checked.copyItem(at: app, to: staged)
        } catch {
            try? FileManager.checked.removeItem(at: staged)
            await mounter.detach(volume)
            throw error
        }
        await mounter.detach(volume)
        return staged
    }

    /// Throws unless `image` has the release's size and SHA-256.
    static func check(_ image: URL, against release: ClassicRelease) throws {
        let size = (try FileManager.checked.attributesOfItem(atPath: image.path)[.size] as? NSNumber)?.int64Value
        guard size == release.length else { throw ClassicSwitchError("the disk image is \(size ?? -1) bytes, not \(release.length)") }
        let digest = try ArchiveSignaturePQ.sha256Hex(Data(blockingContentsOf: image, options: .mappedIfSafe))
        guard digest == release.sha256 else { throw ClassicSwitchError("the disk image's SHA-256 is \(digest), not the release's") }
    }

    /// The app on `volume` with this app's bundle id, the release's build and this app's team.
    func checkedApp(in volume: URL, release: ClassicRelease) throws -> URL {
        let apps = (try? FileManager.checked.contentsOfDirectory(at: volume, includingPropertiesForKeys: nil)) ?? []
        guard let app = apps.first(where: { $0.pathExtension == "app" && Bundle(url: $0)?.bundleIdentifier == bundleIdentifier })
        else { throw ClassicSwitchError("the disk image holds no \(bundleIdentifier)") }
        let build = Bundle(url: app)?.infoDictionary?["CFBundleVersion"] as? String
        guard build == release.build else { throw ClassicSwitchError("the disk image holds build \(build ?? "?"), not \(release.build)") }
        let report = try inspector.inspect(appURL: app, teamIdentifier: teamID)
        try AppSignatureVerifier(teamIdentifier: teamID).verify(report, bundleIdentifier: bundleIdentifier)
        return app
    }
}

/// Classic in the running app's place, and what undoing that needs.
struct ClassicSwap: Sendable {
    let current: URL
    let runningBuild: String
    /// Classic's automatic install before the switch turned it off; nil when it was never set.
    let automaticInstall: Bool?
    /// The shared edition choice before NEXT staged Classic, restored if the quit is refused.
    let previousEdition: String?

    /// Keeps the running build, then puts `staged` (Classic) in its place by an atomic rename on the same
    /// volume. A failure removes `staged` and leaves the running app as it was.
    nonisolated static func perform(current: URL, staged: URL, runningBuild: String, store: KeptVersionStore, limit: Int,
                                    record: KeptRecord) throws {
        let files = FileManager.default
        do {
            try store.keep(bundle: current, build: runningBuild, limit: limit, record: record, check: .later)
            try RollbackSwap.retryingInterrupted {
                _ = try files.replaceItemAt(current, withItemAt: staged, options: .usingNewMetadataOnly)
            }
        } catch {
            try? files.removeItem(at: staged)
            throw error
        }
    }

    /// Puts the kept running build back where Classic now is (a refused quit).
    nonisolated static func undo(current: URL, runningBuild: String, store: KeptVersionStore) throws {
        let files = FileManager.checked
        let kept = store.root.appending(path: runningBuild, directoryHint: .isDirectory)
            .appending(path: current.lastPathComponent, directoryHint: .isDirectory)
        let staged = current.deletingLastPathComponent()
            .appending(path: "\(ClassicDownload.stagedPrefix)\(UUID().uuidString)-\(current.lastPathComponent)", directoryHint: .isDirectory)
        // A copy, not a move: the kept build stays kept, as after any update.
        try files.copyItem(at: kept, to: staged)
        do {
            try RollbackSwap.retryingInterrupted {
                _ = try files.replaceItemAt(current, withItemAt: staged, options: .usingNewMetadataOnly)
            }
        } catch {
            try? files.removeItem(at: staged)
            throw error
        }
    }

    /// Removes a Classic copy a switch left beside `current` (the app was killed between the copy and the
    /// rename). Returns what it removed.
    nonisolated static func recover(current: URL) -> [String] {
        let folder = current.deletingLastPathComponent()
        guard let names = try? FileManager.checked.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.filter { $0.hasPrefix(ClassicDownload.stagedPrefix) && $0.hasSuffix("-\(current.lastPathComponent)") }.compactMap { name in
            (try? FileManager.checked.removeItem(at: folder.appending(path: name, directoryHint: .isDirectory))) == nil ? nil : "removed \(name)"
        }
    }
}

nonisolated extension UpdaterStrings {
    static var classicTitle: String { text("updater.classic.title", "Switch to cmux Classic") }
    static func classicDetail(_ version: String) -> String {
        format("updater.classic.detail", "Replaces this app with cmux Classic %@. Your Classic workspaces come back as you left them.", version)
    }
    static func classicLabel(_ version: String) -> String { format("updater.classic.label", "cmux Classic %@", version) }
    static var classicAction: String { text("updater.classic.action", "Switch to Classic cmux") }
    static var classicDialogTitle: String { text("updater.classic.dialog.title", "Switch to cmux Classic?") }
    static func classicDialogDownload(_ version: String) -> String {
        format("updater.classic.dialog.download", "cmux downloads Classic %@, puts it in place of this app and reopens.", version)
    }
    static var classicDialogSessions: String {
        text("updater.classic.dialog.sessions",
             "Terminals and agents running here stop. Your windows and workspaces here are saved for when you come back.")
    }
    static var classicDialogReturn: String {
        text("updater.classic.dialog.return", "To come back, install the update cmux Classic offers.")
    }
    static var classicDialogCancel: String { text("updater.classic.dialog.cancel", "Cancel") }
    static var classicFailed: String {
        // retry-prompt-ok: switching to Classic downloads and replaces the app
        text("updater.classic.failed", "Couldn't switch to cmux Classic: it didn't download or didn't pass its checks. Try again.")
    }
    static var classicReopen: String {
        text("updater.classic.reopen", "cmux Classic is in place. Quit cmux and open it again to finish.")
    }
}
