public import CmuxNextCompat
public import Foundation

public typealias BuildPullRequests = CmuxNextCompat.BuildPullRequests

nonisolated extension BuildPullRequests {
    /// The builds a span covers, newest first: every indexed build after `installed` through
    /// `offered`, compared as build numbers. Names that are not build numbers are left out.
    public static func builds(in index: [ReleaseNotesIndexEntry], after installed: String, through offered: String) -> [String] {
        index.map(\.build)
            .filter { ReleaseNotesStore.isSafeName($0) }
            .filter { InstalledBuildWatch.isNewer($0, than: installed) && !InstalledBuildWatch.isNewer($0, than: offered) }
            .sorted { InstalledBuildWatch.isNewer($0, than: $1) }
    }

    /// The span's pull requests from its builds' notes (any order): newest build first, one row
    /// per PR (the newest notes' wording wins), internal PRs counted, commits without a PR left out.
    public init(notes: [ReleaseNotes]) {
        var seen = Set<Int>()
        var internalCount = 0
        var areas: [String] = []
        var byArea: [String: [Item]] = [:]
        var other: [Item] = []
        let newestFirst = notes.sorted { InstalledBuildWatch.isNewer($0.build, than: $1.build) }
        for build in newestFirst {
            for change in build.changeItems {
                guard let pr = change.pr, let url = change.url, seen.insert(pr).inserted else { continue }
                if change.isInternal == true {
                    internalCount += 1
                    continue
                }
                let item = Item(pr: pr, title: change.title, author: change.author, url: url, build: build.build)
                let area = change.area?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if area.isEmpty {
                    other.append(item)
                } else {
                    if byArea[area] == nil { areas.append(area) }
                    byArea[area, default: []].append(item)
                }
            }
        }
        var groups = areas.map { Group(area: $0, items: byArea[$0] ?? []) }
        if !other.isEmpty { groups.append(Group(area: nil, items: other)) }
        self.init(groups: groups, internalCount: internalCount)
    }
}
