import CmuxUpdater
public import Foundation

/// The channels view's data (Settings > Updates): every ring's recent builds with their canary
/// verdicts and pulls, which one this Mac runs, and which it kept for rollback. Read on demand,
/// from the appcast the updater installs from (which builds exist) and the files the feed
/// publishes next to it (notes, verdicts, pulls); nothing polls.
extension UpdaterService {
    /// The tracks, one per ring, slowest first. Offline, the verified notes cache answers and
    /// verdicts and pulls read as unknown.
    public func channelTracks(limit: Int = 10, before: String? = nil) async -> [ChannelTrack] {
        let store = changelogNotes
        let index = Self.older(await store?.index() ?? [], than: before)
        let folder = store.map { Self.channelFolder(notesBase: $0.notesBase) }
        let limit = max(0, limit)
        let recent = Array(index.prefix(limit))
        let kept = await Task.detached { [keptVersions] in Set(keptVersions.list(teams: false).map(\.build)) }.value
        async let verdicts = Self.verdicts(for: recent.map(\.build), in: folder)
        async let pulled = Self.pulled(in: folder)
        async let feed = feedItems()
        // The appcast decides which builds exist; the index (and each build's notes) only adds
        // titles and commits. A build the appcast offers before its notes land still needs its
        // verdict, read once the feed says which builds those are.
        let items = await feed.filter { item in before.map { KeptVersionStore.isNewer($0, than: item.version) } ?? true }
        let tip = identity.isTipBuild
        let ahead = tip ? [] : ChannelTrack.nightlyFeedOnly(items, index: index, followed: ring).prefix(limit).map(\.version)
        async let aheadVerdicts = Self.verdicts(for: Array(ahead), in: folder)
        let allVerdicts = (await verdicts).merging(await aheadVerdicts) { first, _ in first }
        return ChannelTrack.tracks(index: recent, verdicts: allVerdicts, pulled: await pulled,
                                   installedBuild: identity.build, keptBuilds: kept, followed: ring, limit: limit,
                                   feedItems: items, tipFeed: tip)
    }

    /// `index`'s entries older than `build` (all of them with no build): Go back's window, which
    /// starts below the running build however many newer builds the feed lists.
    nonisolated static func older(_ index: [ReleaseNotesIndexEntry], than build: String?) -> [ReleaseNotesIndexEntry] {
        guard let build else { return index }
        return index.filter { KeptVersionStore.isNewer(build, than: $0.build) }
    }

    /// Every item of this app's feed the fastest ring sees; none offline or for a build that
    /// follows no feed.
    func feedItems() async -> [AppcastItem] {
        guard switchesBuilds else { return [] }
        let allowed = identity.feed().channel.allowedSparkleChannels(ring: .dev)
        var feedIdentity = identity
        if let testFeedURL { feedIdentity.infoFeedURL = testFeedURL }
        return (try? await prober.offered(feedIdentity, allowedChannels: allowed)) ?? []
    }

    /// Where the cmux NEXT feed keeps `verdicts/` and `pulled.json`: beside its appcast
    /// (`/nightly-next/next/`). A DEV build's notes and the legacy NIGHTLY feed live one folder up
    /// (`/nightly-next/`) under the same build numbers, so they read the cmux NEXT folder.
    nonisolated static func channelFolder(notesBase: URL) -> URL {
        let folder = notesBase.deletingLastPathComponent()
        return folder.path.hasSuffix("/nightly-next") || folder.path.hasSuffix("/nightly-next/")
            ? folder.appending(path: "next", directoryHint: .isDirectory) : folder
    }

    /// Each build's `verdicts/<build>.json` verdict (pass, fail, skipped), read in parallel.
    nonisolated static func verdicts(for builds: [String], in folder: URL?,
                                     fetch: @escaping @Sendable (URL) async -> Data? = PulledBuildWatch.download) async -> [String: String] {
        guard let folder else { return [:] }
        return await withTaskGroup(of: (String, String?).self) { group in
            for build in builds where ReleaseNotesStore.isSafeName(build) {
                group.addTask {
                    let data = await fetch(folder.appending(path: "verdicts/\(build).json"))
                    let doc = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    return (build, doc?["verdict"] as? String)
                }
            }
            var result: [String: String] = [:]
            for await (build, verdict) in group { result[build] = verdict }
            return result
        }
    }

    /// The feed's `pulled.json`, or none.
    nonisolated static func pulled(in folder: URL?,
                                   fetch: @Sendable (URL) async -> Data? = PulledBuildWatch.download) async -> [PulledBuild] {
        guard let folder, let data = await fetch(folder.appending(path: "pulled.json")) else { return [] }
        return PulledBuild.decode(data)
    }
}

extension UpdaterService {
    /// ``switchChannel(to:)`` by name (`stable`, `nightly`, `dev`); nil means the counterpart of
    /// the running app. On the DEV app `nightly` names cmux NEXT's NIGHTLY, its counterpart.
    @discardableResult
    public func switchChannel(named name: String?) throws -> Task<String?, Never> {
        let counterpart = identity.channelSwitchTarget
        let requested = name.flatMap { name in
            counterpart.flatMap { $0.isNamed(name) ? $0 : nil } ?? AppChannelSwitchTarget(rawValue: name.lowercased())
        }
        guard let target = requested ?? identity.channelSwitchTarget, name == nil || requested != nil else {
            throw UpdaterUnavailable.cannotSwitch(to: name ?? "?", from: identity.track)
        }
        return try switchChannel(to: target)
    }

    /// Why switching channels is impossible here (DEV/RC builds have no counterpart), or nil.
    public var channelSwitchUnavailableReason: String? {
        guard let target = identity.channelSwitchTarget else {
            return UpdaterUnavailable.cannotSwitch(to: "stable/nightly", from: identity.track).description
        }
        return managedChannelRefusal(target)?.description
    }

    /// Why installing is impossible here, or nil.
    public var installUnavailableReason: String? {
        controller != nil && disabledReason == nil ? nil : UpdaterUnavailable(reason: disabledReason).description
    }
}
