public import CmuxUpdater
public import Foundation

/// One build on a release channel's track (Settings > Updates, the channels view): what it is,
/// how it fared, and whether this Mac runs it or kept it for an instant rollback.
nonisolated public struct ChannelBuild: Equatable, Sendable {
    /// How the build fared after it was published.
    public enum Health: String, Equatable, Sendable {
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

    /// GitHub's compare page from `installed` to this build: what changes on installing it.
    /// Nil for the installed build itself or when either commit is unknown.
    public func compareURL(from installed: ChannelBuild?) -> URL? {
        guard let from = installed?.commit, let to = commit, from != to, Self.isCommit(from), Self.isCommit(to) else { return nil }
        return URL(string: "\(Self.repository)/compare/\(from)...\(to)")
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

    /// The tracks shown today, one per ring, slowest first (Stable, Nightly, Canary, Dev).
    /// The Nightly track is every build the appcast offers this Mac's ring plus the older builds
    /// the feed's build index still lists (the appcast keeps only its newest items), each with its
    /// canary verdict or pull. The appcast decides which builds exist: a build it offers whose
    /// notes are not published yet is listed (no commit, no titles) and switchable, so the list
    /// never trails what the updater installs. Dev takes
    /// every build CI publishes (`cmux-next-dev` first, then `cmux-next` once promoted), so its
    /// track is the same index; Stable and Canary have no builds until CI publishes them.
    /// - Parameters:
    ///   - index: `notes/index.json`, newest first.
    ///   - verdicts: each build's canary verdict (`verdicts/<build>.json`: pass, fail, skipped).
    ///   - pulled: the feed's `pulled.json`.
    ///   - installedBuild: the running build.
    ///   - keptBuilds: the builds this Mac kept for rollback.
    ///   - followed: the ring `updates.channel` picks.
    ///   - limit: how many recent builds a track shows.
    ///   - feedItems: this app's own feed. The Dev track also lists its builds the index lacks: the
    ///     published DEV app's tip feed has no notes index, so its builds come only from there.
    ///   - tipFeed: `feedItems` is the DEV app's tip feed, whose builds are not nightlies: the
    ///     Nightly track stays the index alone.
    public static func tracks(index: [ReleaseNotesIndexEntry], verdicts: [String: String], pulled: [PulledBuild],
                              installedBuild: String, keptBuilds: Set<String>, followed: UpdateRing,
                              limit: Int = 10, feedItems: [AppcastItem] = [], tipFeed: Bool = false) -> [ChannelTrack] {
        let request: [String: Any] = [
            "index": index.map(Self.indexFields), "verdicts": verdicts,
            "pulled": pulled.map { ["build": $0.build, "reason": $0.reason] },
            "installedBuild": installedBuild, "keptBuilds": Array(keptBuilds), "followed": followed.rawValue,
            "limit": limit, "feedItems": feedItems.map(Self.feedFields), "tipFeed": tipFeed,
        ]
        let reply = UpdaterRust.call("channels.tracks", request) as? [[String: Any]] ?? []
        return reply.compactMap { track in
            guard let ring = (track["ring"] as? String).flatMap(UpdateRing.init(rawValue:)) else { return nil }
            let builds = (track["builds"] as? [[String: Any]] ?? []).map { build in
                ChannelBuild(build: build["build"] as? String ?? "", shortVersion: build["shortVersion"] as? String ?? "",
                             date: build["date"] as? String ?? "", commit: build["commit"] as? String,
                             health: (build["health"] as? String).flatMap(ChannelBuild.Health.init(rawValue:)) ?? .pending,
                             pulledReason: build["pulledReason"] as? String,
                             isInstalled: build["isInstalled"] as? Bool ?? false, isKept: build["isKept"] as? Bool ?? false)
            }
            return ChannelTrack(ring: ring, builds: builds, isFollowed: track["isFollowed"] as? Bool ?? false,
                                releaseURL: (track["releaseURL"] as? String).flatMap(URL.init(string:)))
        }
    }

    /// The appcast's items the Nightly track lists that the notes index lacks: each one the
    /// updater offers on the Nightly ring or the followed one, whichever is faster (the rings are a
    /// ladder), so the running build is never missing from its own list. In Rust (`channels.nightly_feed_only`).
    static func nightlyFeedOnly(_ feedItems: [AppcastItem], index: [ReleaseNotesIndexEntry], followed: UpdateRing) -> [AppcastItem] {
        let request: [String: Any] = ["feedItems": feedItems.map(Self.feedFields), "indexed": index.map(\.build),
                                      "followed": followed.rawValue]
        let picks = UpdaterRust.call("channels.nightly_feed_only", request) as? [Int] ?? []
        return picks.filter(feedItems.indices.contains).map { feedItems[$0] }
    }

    private static func indexFields(_ entry: ReleaseNotesIndexEntry) -> [String: Any] {
        var fields: [String: Any] = ["build": entry.build, "shortVersion": entry.shortVersion, "date": entry.date]
        fields["head"] = entry.head
        return fields
    }

    private static func feedFields(_ item: AppcastItem) -> [String: Any] {
        var fields: [String: Any] = ["version": item.version, "displayVersion": item.displayVersion]
        fields["date"] = item.date?.timeIntervalSince1970
        fields["channel"] = item.sparkleChannel
        return fields
    }
}
