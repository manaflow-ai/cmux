import CmuxNextCompat
import CmuxNextWakeups
import CmuxUpdater
public import Foundation
import os

/// Switch to any build a Channels track lists, older or newer (Leo 2026-10-23: "and of course be
/// able to hot swap your dev build for any other dev build..."). A kept build swaps at once; any
/// other is downloaded, checked (this app's Developer ID team, bundle id and the build asked
/// for), kept, and then takes the one swap path a rollback takes (``UpdateDropBack``): the stores
/// check, the running build kept so the switch can be undone, one restart with every session.
extension UpdaterService {
    /// Whether this app can switch builds: a release build that runs Sparkle (a local DEV build
    /// follows no feed, and a managed policy that turns updates off turns this off too).
    public var switchesBuilds: Bool {
        identity.sparkleDisabledReason(managedPolicyDisablesUpdates: policy.disablesUpdates) == nil
    }

    /// The Channels card's Switch: restarts into `build`. Nil when it runs (the app quits), else
    /// what the person reads.
    public func switchToBuild(_ build: String) async -> String? {
        guard switchesBuilds else { return UpdaterStrings.channelsSwitchUnavailable }
        guard build != identity.build else { return UpdaterStrings.channelsSwitchAlreadyHere }
        guard !switchRunning else { return RollbackRefusal.busy.message }
        switchRunning = true
        defer { switchRunning = false }
        // A pulled build is never switched to, kept or not: the Channels card offers it no Switch, and
        // `updates.switch_build` (the CLI) asks for it by number.
        let folder = changelogNotes.map { Self.channelFolder(notesBase: $0.notesBase) }
        if await Self.pulled(in: folder).contains(where: { $0.build == build }) { return UpdaterStrings.channelsSwitchPulled }
        // A directory listing and a read of each kept bundle's Info.plist: file I/O on the files lane.
        let store = keptVersions
        let kept = (try? await work.run(.userVisible, mayBlock: .files) { store.list(teams: false).contains { $0.build == build } }) ?? false
        if !kept {
            buildSwitchProgress = BuildSwitchProgress(build: build, stage: .download)
            revert = RevertProgress(step: .downloading, target: build)
            if let failure = await downloadForSwitch(build) {
                buildSwitchProgress = nil
                revert = RevertProgress(step: .failed, target: build, failure: failure)
                return failure
            }
            // Its first launch is the relaunch below: the check macOS makes of a new bundle runs now,
            // under Verifying, rather than with the windows already gone (KeptWarmup).
            await KeptWarmup.warm(store: store, build: build, log: log, runningBuild: identity.build)
        }
        log.append("switch: \(identity.build) -> \(build)")
        return await UpdateDropBack(self).failure(to: build, stateDirectories: pulledWatch.stateDirectories(), claimed: true)
    }

    /// Verifies a normal Sparkle appcast update item against `<dmg>.signature.json` before Sparkle
    /// downloads or prompts for it (CMUX-2531). Enforces the 30-day freshness ceiling, ML-DSA-87
    /// hybrid signature, and the one-way local PQ downgrade ratchet.
    func verifySparkleUpdateItem(
        _ item: UpdateVerificationTarget,
        policy: ArchiveSignaturePQPolicy = ArchiveSignaturePQPolicy.fromBundle(),
        ratchet overrideRatchet: ArchiveSignaturePQRatchet? = nil,
        fetch: @Sendable (URL) async -> ArchiveSignature.SidecarFetchResult = ArchiveSignature.downloadSidecar
    ) async -> String? {
        guard let url = item.fileURL else { return "update item has no download URL" }
        // Never pollute UserDefaults.standard when evaluating a local/test feed override.
        let ratchet: ArchiveSignaturePQRatchet? = overrideRatchet ?? (testFeedURL == nil ? .standard : nil)
        // Test feeds over loopback HTTP do not publish HTTPS sidecars unless policy requires PQ.
        if url.scheme != "https" {
            if policy.requirePQ || ratchet?.isArmed == true {
                return "non-HTTPS update URL refused while post-quantum verification is required"
            }
            return nil
        }
        let sidecar = await ArchiveSignature.fetchPublished(for: url, fetch: fetch)
        let nowDate = now()
        switch sidecar {
        case .failed(let reason):
            return reason
        case .notFound:
            if ratchet?.isArmed == true {
                return "missing signature sidecar refused: post-quantum ML-DSA-87 ratchet is armed"
            }
            if policy.requirePQ {
                return "missing signature sidecar refused: post-quantum ML-DSA-87 signature is required by policy"
            }
            return nil
        case .found(let sig):
            return ArchiveSignaturePQ.failure(
                checkingMetadata: sig,
                archiveName: url.lastPathComponent,
                expectedLength: item.contentLength,
                expectedEdSignature: item.edSignature,
                policy: policy,
                ratchet: ratchet,
                now: nowDate
            )
        }
    }

    /// Downloads, checks and keeps `build` for ``switchToBuild(_:)``, moving
    /// ``buildSwitchProgress`` along; nil once kept, else what the person reads.
    private func downloadForSwitch(_ build: String) async -> String? {
        guard let source = await switchDownload(for: build) else { return UpdaterStrings.channelsSwitchGone }
        // The EdDSA + hybrid ML-DSA-87 check (CMUX-2531): always fetch `<dmg>.signature.json`
        // status-aware and fail closed on transport/5xx/corrupt JSON errors or feed disagreement.
        let sidecar = await ArchiveSignature.fetchPublished(for: source.url)
        let signature: ArchiveSignature
        switch ArchiveSignature.resolve(feed: source.signature, sidecar: sidecar) {
        case .success(let resolved):
            signature = resolved
        case .failure(let reason):
            log.append("switch: \(build) signature check failed: \(reason)")
            return reason == "build has no published signature"
                ? UpdaterStrings.channelsSwitchUnsigned
                : UpdaterStrings.channelsSwitchFailed
        }
        log.append("switch: downloading \(build) from \(source.url.absoluteString)")
        let started = ContinuousClock.now
        // The download reports from its own queue; each step lands on the main actor and never moves
        // the cards back a stage (a late download step after the checks began is dropped): the
        // Channels card's button and the sidebar's notice card.
        let delivery = MainDelivery()
        let progress: @Sendable (BuildSwitchProgress) -> Void = { [self] step in
            delivery.run { [self] in
                guard let current = buildSwitchProgress, current.build == step.build,
                      current.stage.order <= step.stage.order else { return }
                buildSwitchProgress = step
                revert = step.stage == .download ? RevertProgress(step: .downloading, target: build, fraction: step.fraction)
                    : RevertProgress(step: .verifying, target: build)
            }
        }
        // Historical build switches inspect immutable `--write-once` sidecars, so omit the 30-day
        // forward-update age ceiling while still enforcing ML-DSA-87, SHA-256, non-future `signedAt`,
        // and the one-way PQ ratchet (never arming `.standard` when using a test feed override).
        let switchPolicy = ArchiveSignaturePQPolicy.fromBundle().withoutAgeCeiling
        let switchRatchet: ArchiveSignaturePQRatchet? = testFeedURL == nil ? .standard : nil
        // The running app's team is its own code's: no file read.
        if let failure = await BuildSwitchDownload(store: keptVersions, bundleIdentifier: identity.bundleIdentifier,
                                                   teamID: UpdateDropBack.runningTeam,
                                                   publicEDKey: Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
                                                   pqPolicy: switchPolicy,
                                                   pqRatchet: switchRatchet,
                                                   progress: progress)
            .keep(build: build, from: source.url, signature: signature) {
            // The reason names the step and its error: the log keeps it, the person reads plain words.
            log.append("switch: \(build) not kept: \(failure)")
            return UpdaterStrings.channelsSwitchFailed
        }
        log.append("switch: \(build) downloaded and checked in \(started.duration(to: .now))")
        return nil
    }

    /// Where `build` downloads from: its item in this app's feed (with the item's signature), else
    /// (cmux NEXT's nightly feed, which keeps only its newest items) the DMG CI left beside the
    /// feed under the build's number, for a build the feed's notes index lists and the pulled list
    /// does not.
    func switchDownload(for build: String) async -> (url: URL, signature: ArchiveSignature?)? {
        let offered = await feedItems()
        let folder = changelogNotes.map { Self.channelFolder(notesBase: $0.notesBase) }
        if let item = offered.first(where: { $0.version == build }), let url = item.downloadURL {
            return url.scheme == "https" ? (url, item.signature) : nil
        }
        let feed = identity.feed()
        guard feed.channel == .nightlyNext, !identity.isTipBuild, let folder,
              await (changelogNotes?.index() ?? []).contains(where: { $0.build == build }),
              !(await Self.pulled(in: folder)).contains(where: { $0.build == build })
        else { return nil }
        // The DMG sits beside this app's own feed, not with the verdicts: since #36287 the one feed
        // publishes to `/nightly-next/` while verdicts and pulls stay in `/nightly-next/next/`, and a
        // build of the other identity would not install here anyway.
        guard let feedFolder = URL(string: feed.url)?.deletingLastPathComponent() else { return nil }
        return Self.nightlyDiskImageURL(build: build, in: feedFolder).map { ($0, nil) }
    }

    /// The DMG cmux NEXT's nightly publisher writes for `build` beside its feed; nil for a name
    /// that is not a build number.
    nonisolated static func nightlyDiskImageURL(build: String, in folder: URL,
                                                architecture: UpdateHostArchitecture = .current) -> URL? {
        guard !build.isEmpty, build.allSatisfy(\.isNumber), folder.scheme == "https" else { return nil }
        return folder.appending(path: "cmux-nightly-next-macos-\(architecture.rawValue)-\(build).dmg")
    }
}

/// Downloads one build's DMG and keeps its app beside the builds kept for rollback, after the
/// DMG's EdDSA signature (``ArchiveSignature``) and the same checks the channel switch makes of a
/// downloaded app plus the build number.
nonisolated struct BuildSwitchDownload: Sendable {
    var store: KeptVersionStore
    var bundleIdentifier: String?
    /// The running app's signing team; nil (an unsigned app) refuses every download.
    var teamID: String?
    /// The running app's `SUPublicEDKey`; nil refuses every download.
    var publicEDKey: String?
    /// Hybrid ML-DSA-87 + freshness policy (CMUX-2531); defaults to Info.plist keys.
    var pqPolicy: ArchiveSignaturePQPolicy = ArchiveSignaturePQPolicy.fromBundle()
    /// One-way PQ downgrade ratchet; nil in isolated unit tests, `.standard` in production.
    var pqRatchet: ArchiveSignaturePQRatchet? = nil
    var downloader: any AppChannelDownloading = URLSessionAppChannelDownloader()
    var mounter: any DiskImageMounting = HdiutilDiskImageMounter()
    var inspector: any AppSignatureInspecting = SecurityAppSignatureInspector()
    var temporaryDirectory: URL = FileManager.default.temporaryDirectory
    /// Each step of ``keep(build:from:signature:)``: the downloaded fraction, then the checks.
    var progress: @Sendable (BuildSwitchProgress) -> Void = { _ in }

    /// Nil once `build` is kept, else why not. Off the main actor: the download, the mount, the
    /// signature check and the copy of the app all take seconds.
    @concurrent
    func keep(build: String, from url: URL, signature: ArchiveSignature) async -> String? {
        guard let bundleIdentifier, let teamID else { return "this app is not signed" }
        let files = FileManager.checked
        let work = temporaryDirectory.appending(path: "cmux-build-switch-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: work) }
        let image = work.appending(path: "\(build).dmg")
        do {
            try files.createDirectory(at: work, withIntermediateDirectories: true)
            // One step per whole percent: the card redraws a hundred times, not once per packet.
            let reported = OSAllocatedUnfairLock(initialState: -1)
            try await downloader.download(from: url, to: image) { [progress] fraction in
                let percent = fraction.map { Int(($0 * 100).rounded(.down)) } ?? -1
                guard reported.withLock({ last in defer { last = percent }; return last != percent }) else { return }
                progress(BuildSwitchProgress(build: build, stage: .download, fraction: fraction))
            }
        } catch {
            return "download failed: \(error)"
        }
        progress(BuildSwitchProgress(build: build, stage: .verify))
        // Before the mount: hdiutil never opens an image this app's key did not sign.
        if let failure = signature.failure(
            checking: image,
            publicKey: publicEDKey,
            archiveName: url.lastPathComponent,
            pqPolicy: pqPolicy,
            pqRatchet: pqRatchet
        ) { return failure }
        let volume: URL
        do { volume = try await mounter.attach(image) } catch { return "could not open the disk image: \(error)" }
        let failure = keepApp(build: build, volume: volume, bundleIdentifier: bundleIdentifier, teamID: teamID)
        await mounter.detach(volume)
        return failure
    }

    private func keepApp(build: String, volume: URL, bundleIdentifier: String, teamID: String) -> String? {
        let apps = (try? FileManager.checked.contentsOfDirectory(at: volume, includingPropertiesForKeys: nil)) ?? []
        guard let app = apps.first(where: { $0.pathExtension == "app" && Bundle(url: $0)?.bundleIdentifier == bundleIdentifier })
        else { return "the disk image holds no \(bundleIdentifier)" }
        let version = Bundle(url: app)?.infoDictionary?["CFBundleVersion"] as? String
        guard version == build else { return "the disk image holds build \(version ?? "?"), not \(build)" }
        do {
            let report = try inspector.inspect(appURL: app, teamIdentifier: teamID)
            try AppSignatureVerifier(teamIdentifier: teamID).verify(report, bundleIdentifier: bundleIdentifier)
        } catch {
            return "the app's signature does not check: \(error)"
        }
        // Kept without a prune: an older build than every kept one would be pruned at once. The
        // swap that follows prunes when it keeps the running build. The full check just ran on the
        // read-only disk image: the copy is sealed with its team, so going back to it skips that check.
        let record = KeptRecord(build: build, teamID: teamID)
        do { try store.keep(bundle: app, build: build, limit: nil, record: record, check: .checkedSource) } catch { return "could not keep it: \(error)" }
        return nil
    }
}

nonisolated extension UpdaterStrings {
    static var channelsSwitch: String { text("updater.channels.switch", "Switch") }
    static var channelsSwitchUnavailable: String {
        text("updater.channels.switchUnavailable", "This build doesn't get updates, so it can't switch builds.")
    }
    static var channelsSwitchAlreadyHere: String { text("updater.channels.switchAlreadyHere", "This Mac already runs that build.") }
    static var channelsSwitchPulled: String {
        text("updater.channels.switchPulled", "That build was pulled from the feed. Pick another one.")
    }
    static var channelsSwitchUnsigned: String {
        text("updater.channels.switchUnsigned", "That build is too old to download. It installs only if this Mac kept a copy.")
    }
    static var channelsSwitchGone: String {
        text("updater.channels.switchGone", "That build is no longer offered for download.")
    }
    static var channelsSwitchFailed: String {
        // retry-prompt-ok: switching builds downloads and replaces binaries
        text("updater.channels.switchFailedPlain", "Couldn't switch: that build didn't download or didn't pass its checks. Try again.")
    }
}
