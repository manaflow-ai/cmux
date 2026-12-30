public import CmuxNextWebUpdates
import Foundation

@MainActor
struct UpdaterBuildListBridge {
    let service: UpdaterService

    func recentBuilds(limit: Int) async -> [RecentBuild] {
        let tracks = await service.channelTracks(limit: limit)
        let builds = tracks.first(where: { $0.ring == .nightly && !$0.builds.isEmpty })?.builds
            ?? tracks.first(where: { !$0.builds.isEmpty })?.builds ?? []
        let store = service.changelogNotes
        let titles: [String: [String]] = await withTaskGroup(of: (String, [String]).self) { group in
            for build in builds.map(\.build) {
                group.addTask { (build, Array((await store?.notes(for: build)?.items ?? []).map(\.title).prefix(3))) }
            }
            var result: [String: [String]] = [:]
            for await (build, list) in group { result[build] = list }
            return result
        }
        return Self.recentBuilds(builds, titles: titles, switches: service.switchesBuilds)
    }

    nonisolated static func recentBuildsLimit(_ value: Double?) -> Int {
        guard let value, value.isFinite, let whole = Int(exactly: value.rounded(.down)) else { return 10 }
        return max(1, min(50, whole))
    }

    nonisolated static func recentBuilds(_ builds: [ChannelBuild], titles: [String: [String]], switches: Bool) -> [RecentBuild] {
        builds.map { build in
            RecentBuild(build: build.build, version: build.shortVersion, date: build.date, commit: build.commit,
                        health: build.health.rawValue, pulledReason: build.pulledReason, installed: build.isInstalled,
                        kept: build.isKept, switchable: switches && !build.isInstalled && build.health != .pulled,
                        titles: titles[build.build] ?? [])
        }
    }
}

/// Leo (2026-11-02): "austin and aziz hit it for some reason so idk if i should go without a way to
/// revert nightlies to an older version convieniently". The list the palette's Install an Earlier
/// Nightly… shows in Settings and `cmux nightly list|install` reads; the install itself is
/// ``switchToBuild(_:)``, which skips the build left behind so the updater does not bring it back.
extension UpdaterService {
    public var installEarlierBuildUnavailableReason: String? { switchesBuilds ? nil : UpdaterStrings.channelsSwitchUnavailable }
    public func recentBuilds(limit: Int = 10) async -> [RecentBuild] { await UpdaterBuildListBridge(service: self).recentBuilds(limit: limit) }
    nonisolated public static func recentBuildsLimit(_ value: Double?) -> Int { UpdaterBuildListBridge.recentBuildsLimit(value) }
    nonisolated static func recentBuilds(_ builds: [ChannelBuild], titles: [String: [String]], switches: Bool) -> [RecentBuild] { UpdaterBuildListBridge.recentBuilds(builds, titles: titles, switches: switches) }
}
