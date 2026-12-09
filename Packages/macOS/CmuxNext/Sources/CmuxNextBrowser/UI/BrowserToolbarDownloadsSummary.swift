import CmuxNextCompat
public import Observation

/// What each tab's Downloads button shows (`BrowserToolbarDownloads`): the running downloads' ring in one value,
/// written only when it changes (at most once per whole percent, never on each progress report), and each tab's count
/// of this run's downloads in its own observed key. Every live page has a toolbar, and toolbars that each read the
/// whole list and every running download's bytes all woke on every progress report of every download.
@Observable
public final class BrowserToolbarDownloadsSummary {
    /// The running downloads, as every Downloads button draws them.
    public struct Running: Equatable, Sendable {
        public var inProgress = false
        public var progress: Double?
    }

    public private(set) var running = Running()
    @ObservationIgnored private let tabCounts = ObservedMap<String, Int>()
    @ObservationIgnored private var countedTabs: Set<String> = []
    /// Follows the running downloads' statuses and bytes: one follow for the list.
    @ObservationIgnored private var follow: Task<Void, Never>?

    public init() {}

    /// Tab `key`'s button: its own count (observes that key only) and the running ring.
    public func summary(forTab key: String) -> BrowserToolbarDownloads {
        BrowserToolbarDownloads(count: tabCounts[key] ?? 0, inProgress: running.inProgress, progress: running.progress)
    }

    /// The list changed (`items`, and the tab each of this run's downloads came from): writes the counts that changed
    /// and the ring, and follows the running downloads from now on.
    public func update(items: [BrowserDownload], tabs: some Sequence<String>) {
        var counts: [String: Int] = [:]
        for tab in tabs { counts[tab, default: 0] += 1 }
        for tab in countedTabs where counts[tab] == nil { tabCounts[tab] = nil }
        for (tab, count) in counts { tabCounts[tab] = count } // ObservedMap writes only a changed value
        countedTabs = Set(counts.keys)
        let active = items.filter { $0.status == .inProgress }
        set(Self.running(active))
        follow?.cancel()
        follow = active.isEmpty ? nil : Task { [weak self] in
            for await next in ObservationStream({ Self.running(active) }) {
                guard let self else { return }
                self.set(next)
            }
        }
    }

    /// The running downloads' bytes over their sizes, in whole percent steps (so the toolbar redraws at most 100
    /// times per download); nil when none runs or one has no known size.
    public static func progress(of running: [BrowserDownload]) -> Double? {
        guard !running.isEmpty else { return nil }
        var received: Int64 = 0, total: Int64 = 0
        for item in running {
            guard let size = item.totalBytes, size > 0 else { return nil }
            received += min(item.receivedBytes, size)
            total += size
        }
        return (Double(received) / Double(total) * 100).rounded(.down) / 100
    }

    private static func running(_ downloads: [BrowserDownload]) -> Running {
        let active = downloads.filter { $0.status == .inProgress }
        return Running(inProgress: !active.isEmpty, progress: progress(of: active))
    }

    private func set(_ next: Running) {
        if next != running { running = next }
    }
}
