public import CmuxUpdater
public import Foundation

/// The Settings > Updates Channels card (`cmux.settings.channels.state`): every
/// ring's track as JSON for the page, each text localized here so the page draws no strings of
/// its own. Each build's PRs (every one, with its title) come from its signed notes (cached once
/// verified), so the card answers which PRs went into which build (Leo: "hm do we display which prs
/// go into which nightly maybe that'd be useful per thing?"). `ring` is
/// the Channel row's value, which can move before the setting reaches the updater; its way back
/// (``ringReturn(to:)``) is the card's `switch`.
extension UpdaterService {
    public func channelsPageState(ring: UpdateRing? = nil, limit: Int = 10) async -> [String: Any] {
        let shown = ring ?? self.ring
        async let way = ringReturn(to: shown)
        let tracks = await channelTracks(limit: limit)
        let builds = tracks.flatMap(\.builds).map(\.build)
        var prs: [String: [ChannelPR]] = [:]
        if let store = changelogNotes {
            // A build whose notes are not loaded stays out of the map, so it shows no count
            // rather than "PRs (0)".
            prs = await withTaskGroup(of: (String, [ChannelPR]?).self) { group in
                for build in builds {
                    group.addTask { (build, (await store.notes(for: build)?.items).map(ChannelPR.list)) }
                }
                var result: [String: [ChannelPR]] = [:]
                for await (build, numbers) in group { if let numbers { result[build] = numbers } }
                return result
            }
        }
        return Self.channelsPage(tracks: tracks, prs: prs, installedVersion: identity.shortVersion,
                                 ring: shown, way: await way, switches: switchesBuilds)
    }

    /// The card's JSON, built in Rust (`channels.page`, cmux-app-ffi src/updater/channels.rs) from the
    /// tracks, each build's PRs, the way back and this app's localized strings.
    /// - Parameter switches: this app can switch builds (``switchesBuilds``): every build but the
    ///   installed and pulled ones gets the Switch button.
    nonisolated static func channelsPage(tracks: [ChannelTrack], prs: [String: [ChannelPR]], installedVersion: String,
                                         ring: UpdateRing = .nightly, way: RingReturn = .none, switches: Bool = false) -> [String: Any] {
        let wayJSON: [String: Any] = switch way {
        case .none: ["way": "none"]
        case .goBack(let kept): ["way": "goBack", "build": kept.build, "shortVersion": kept.shortVersion]
        case .waits: ["way": "waits"]
        }
        let request: [String: Any] = [
            "tracks": tracks.map {
                ["ring": $0.ring.rawValue, "builds": $0.builds.map(\.channelsJSON), "isFollowed": $0.isFollowed,
                 "releaseUrl": $0.releaseURL?.absoluteString ?? NSNull()] as [String: Any]
            },
            "prs": prs.mapValues { $0.map { ["number": $0.number, "title": $0.title] } },
            "ring": ring.rawValue, "way": wayJSON, "switches": switches, "installedVersion": installedVersion,
            "text": UpdaterStrings.channelsText,
        ]
        return UpdaterRust.call("channels.page", request) as? [String: Any] ?? [:]
    }
}

/// One PR of a build on the Channels card: its number and title from the build's signed notes.
struct ChannelPR: Equatable, Sendable {
    let number: Int
    let title: String

    /// Every PR of the notes once, in their order; items with no PR (direct commits) are left out.
    nonisolated static func list(_ items: [ReleaseNotes.ChangeItem]) -> [ChannelPR] {
        var seen = Set<Int>()
        return items.compactMap { item in
            guard let number = item.pr, seen.insert(number).inserted else { return nil }
            return ChannelPR(number: number, title: item.title)
        }
    }
}

nonisolated extension UpdaterStrings {
    /// Every text of the Channels card by its `channels.page` name; `%@` and `%lld` are filled in Rust.
    static var channelsText: [String: String] {
        [
            "title": text("updater.channels.title", "Channels"),
            "installed": text("updater.channels.installed", "This Mac runs %@."),
            "you_are_here": text("updater.channels.youAreHere", "You Are Here"),
            "following": text("updater.channels.following", "Following"),
            "kept": text("updater.channels.kept", "Kept on This Mac"),
            "compare": text("updater.channels.compare", "Changes Since Yours"),
            "commit": text("updater.channels.commit", "Commit"),
            "release": text("updater.channels.release", "Release Page"),
            "switch": channelsSwitch,
            "empty": text("updater.channels.empty", "No builds on this channel yet."),
            "prs": text("updater.channels.prs", "PRs (%lld)"),
            "goBack": text("updater.channels.goBack", "Go Back to %@"),
            "goBackDetail": text("updater.channels.goBackDetail", "Restarts once into %@, kept on this Mac. Settings and sessions stay."),
            "waits": text("updater.channels.waits", "This Mac stays on %1$@ until %2$@ reaches a newer build."),
            "ring.stable": text("updater.channels.ring.stable", "Stable"),
            "ring.nightly": text("updater.channels.ring.nightly", "Nightly"),
            "ring.canary": text("updater.channels.ring.canary", "Canary"),
            "ring.dev": text("updater.channels.ring.dev", "Dev"),
            "health.promoted": text("updater.channels.promoted", "Promoted"),
            "health.held": text("updater.channels.held", "Held"),
            "health.pulled": text("updater.channels.pulled", "Pulled"),
        ]
    }

    static func channelsGoBackDetail(_ version: String) -> String {
        format("updater.channels.goBackDetail", "Restarts once into %@, kept on this Mac. Settings and sessions stay.", version)
    }
    static var channelsGoBackGone: String { text("updater.channels.goBackGone", "That kept build is no longer the way back.") }
}
