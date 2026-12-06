public import CmuxUpdater
public import Foundation

/// One build on a release channel's track (Settings > Updates, the channels view): what it is,
/// how it fared, and whether this Mac runs it or kept it for an instant rollback.
nonisolated public struct ChannelBuild: Equatable, Sendable, Decodable {
    /// How the build fared after it was published.
    public enum Health: String, Equatable, Sendable, Decodable {
        /// Its canary verdict passed: it was promoted.
        case promoted
        /// Its canary verdict failed: it is held where it is.
        case held
        /// It was taken off the feed (`pulled.json`).
        case pulled
        /// No verdict yet, or the canary skipped it: no badge (most builds; the canary rates few).
        case pending
    }

    public var build: String
    public var shortVersion: String
    /// The day it was published (`YYYY-MM-DD`, as `notes/index.json` writes it).
    public var date: String
    /// The commit it was built from, when the feed says.
    public var commit: String?
    public var health: Health
    /// Why it was pulled, for a pulled build.
    public var pulledReason: String?
    /// This Mac runs it ("You are here").
    public var isInstalled: Bool
    /// This Mac kept a copy, so installing it is an instant rollback.
    public var isKept: Bool

    public init(build: String, shortVersion: String, date: String, commit: String? = nil, health: Health = .pending,
                pulledReason: String? = nil, isInstalled: Bool = false, isKept: Bool = false) {
        self.build = build
        self.shortVersion = shortVersion
        self.date = date
        self.commit = commit
        self.health = health
        self.pulledReason = pulledReason
        self.isInstalled = isInstalled
        self.isKept = isKept
    }

    /// The GitHub commit page the build was cut from.
    public var commitURL: URL? {
        commit.flatMap { Self.isCommit($0) ? URL(string: "\(Self.repository)/commit/\($0)") : nil }
    }

    static let repository = "https://github.com/manaflow-ai/cmux"

    /// A hex commit id, so a feed value never becomes another URL path.
    static func isCommit(_ value: String) -> Bool {
        (7...40).contains(value.count) && value.allSatisfy(\.isHexDigit)
    }
}

/// One release channel's recent builds, newest first.
nonisolated public struct ChannelTrack: Equatable, Sendable {
    public var ring: UpdateRing
    public var builds: [ChannelBuild]
    /// The channel this Mac follows (`updates.channel`).
    public var isFollowed: Bool
    /// The GitHub release that holds this channel's downloads.
    public var releaseURL: URL?

    public init(ring: UpdateRing, builds: [ChannelBuild], isFollowed: Bool, releaseURL: URL? = nil) {
        self.ring = ring
        self.builds = builds
        self.isFollowed = isFollowed
        self.releaseURL = releaseURL
    }

    /// The build this Mac runs, when it is on this track.
    public var installed: ChannelBuild? { builds.first(where: \.isInstalled) }

    /// The tracks shown today, one per ring, slowest first (Stable, Nightly, Canary, Dev), decided in
    /// Rust (`channels.tracks`, cmux-app-ffi src/updater/channels.rs): the Nightly track is the feed's
    /// offered builds plus the older ones `index` lists, each with its `verdicts` entry or pull; Dev
    /// also takes `feedItems` the index lacks; with `tipFeed` Nightly stays the index alone.
    public static func tracks(index: [ReleaseNotesIndexEntry], verdicts: [String: String], pulled: [PulledBuild],
                              installedBuild: String, keptBuilds: Set<String>, followed: UpdateRing,
                              limit: Int = 10, feedItems: [AppcastItem] = [], tipFeed: Bool = false) -> [ChannelTrack] {
        let request: [String: Any] = [
            "index": index.map { ["build": $0.build, "shortVersion": $0.shortVersion, "date": $0.date, "head": $0.head ?? NSNull()] },
            "verdicts": verdicts, "pulled": pulled.map { ["build": $0.build, "reason": $0.reason] },
            "installedBuild": installedBuild, "keptBuilds": Array(keptBuilds), "followed": followed.rawValue,
            "limit": limit, "feedItems": feedItems.map(\.channelsJSON), "tipFeed": tipFeed,
        ]
        struct Wire: Decodable { let ring: String, builds: [ChannelBuild], isFollowed: Bool, releaseUrl: String? }
        guard let reply = UpdaterRust.call("channels.tracks", request),
              let data = try? JSONSerialization.data(withJSONObject: reply),
              let wires = try? JSONDecoder().decode([Wire].self, from: data) else { return [] }
        return wires.compactMap { wire in
            UpdateRing(rawValue: wire.ring).map {
                ChannelTrack(ring: $0, builds: wire.builds, isFollowed: wire.isFollowed, releaseURL: wire.releaseUrl.flatMap(URL.init(string:)))
            }
        }
    }

    /// The versions of the feed's items the Nightly track lists that `index` lacks (`channels.feed_only`).
    static func nightlyFeedOnly(_ feedItems: [AppcastItem], index: [ReleaseNotesIndexEntry], followed: UpdateRing) -> [String] {
        UpdaterRust.call("channels.feed_only", ["feedItems": feedItems.map(\.channelsJSON), "followed": followed.rawValue,
                                                "index": index.map { ["build": $0.build] }]) as? [String] ?? []
    }
}

extension ChannelBuild {
    /// The build as `channels.page` reads it.
    var channelsJSON: [String: Any] {
        ["build": build, "shortVersion": shortVersion, "date": date, "commit": commit ?? NSNull(), "health": health.rawValue,
         "pulledReason": pulledReason ?? NSNull(), "isInstalled": isInstalled, "isKept": isKept]
    }
}

extension AppcastItem {
    /// The item as the `channels.*` ops read it.
    var channelsJSON: [String: Any] {
        ["version": version, "displayVersion": displayVersion, "date": date?.timeIntervalSince1970 ?? NSNull(),
         "sparkleChannel": sparkleChannel ?? NSNull()]
    }
}
