import Foundation

/// What uses this Mac's memory, split for the memory pressure toast: cmux's own processes (the app, its
/// Chromium helpers, page renderers, terminal hosts) apart from the programs the person runs in cmux (shells,
/// builds, language servers, agents and what they start). macOS charges all of them to cmux (one resource
/// coalition), so its out-of-memory dialog names cmux for a build that a terminal runs. Only this Mac's
/// processes count: a Cloud machine's programs use no memory here.
public struct MemoryBreakdown: Sendable, Equatable {
    /// The programs of one name (rustc, sourcekit-lsp), over every tab.
    public struct Group: Sendable, Equatable {
        public var name: String
        public var bytes: UInt64
        /// The group's processes, largest first.
        public var processes: [ProcessKey]
        /// The tab that holds most of the group's memory (Show reveals it).
        public var tabID: String?
        /// The group's processes Stop may end: every one but a terminal's own shell (its tab ends with it).
        public var stoppable: [ProcessKey]

        public var count: Int { processes.count }
    }

    /// cmux's own processes on this Mac.
    public var appBytes: UInt64
    /// Every program on this Mac that runs in a cmux tab.
    public var programBytes: UInt64
    /// The programs by name, largest first.
    public var groups: [Group]

    public init(appBytes: UInt64 = 0, programBytes: UInt64 = 0, groups: [Group] = []) {
        self.appBytes = appBytes
        self.programBytes = programBytes
        self.groups = groups
    }

    /// The breakdown of one sample (``ResourceTarget/everything``). A process two tabs list counts once, for the
    /// first tab that lists it; one a tab owns and another runs counts as cmux's. `alsoOwn`: cmux processes no tab
    /// lists (its daemons), sampled into `set`.
    public init(_ set: ResourceSampleSet, alsoOwn: Set<ProcessKey> = []) {
        func local(_ key: ProcessKey) -> Bool { key.host == ProcessKey.localHost }
        var own = Set(set.shared.map(\.key)).union(alsoOwn).filter(local)
        var shells = Set<ProcessKey>()
        for tab in set.tabs {
            own.formUnion(tab.ownedByApp.filter(local))
            shells.formUnion(tab.shells)
        }
        var counted = Set<ProcessKey>()
        // Per program name: each process and the tab that lists it first.
        var byName: [String: [(key: ProcessKey, bytes: UInt64, tab: String)]] = [:]
        var programBytes: UInt64 = 0
        for tab in set.tabs {
            for key in tab.processes where local(key) && !own.contains(key) && counted.insert(key).inserted {
                guard let sample = set.samples[key] else { continue }
                programBytes += sample.memoryBytes
                let name = sample.name.isEmpty ? "pid \(key.pid)" : sample.name
                byName[name, default: []].append((key, sample.memoryBytes, tab.tabID))
            }
        }
        // A tab's estimate (a mounted terminal surface) is memory of the app process, already in its footprint.
        let appBytes = own.reduce(UInt64(0)) { $0 + (set.samples[$1]?.memoryBytes ?? 0) }
        let groups = byName.map { name, members -> Group in
            let sorted = members.sorted { $0.bytes > $1.bytes }
            var perTab: [String: UInt64] = [:]
            for member in sorted { perTab[member.tab, default: 0] += member.bytes }
            let tab = perTab.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
            let keys = sorted.map(\.key)
            return Group(name: name, bytes: sorted.reduce(0) { $0 + $1.bytes }, processes: keys, tabID: tab,
                         stoppable: keys.filter { !shells.contains($0) })
        }
        self.init(appBytes: appBytes, programBytes: programBytes,
                  groups: groups.sorted { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes })
    }

    /// The groups the toast names: the largest, at most `limit`, each at least `floor` bytes.
    public func named(limit: Int = 3, floor: UInt64 = 256 << 20) -> [Group] {
        Array(groups.prefix { $0.bytes >= floor }.prefix(limit))
    }
}
