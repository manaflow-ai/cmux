public import CoreGraphics
import CmuxNextWakeups
public import Foundation

/// When a tab's last known hover picture is kept in ``TabSnapshotStore`` (Leo 2026-11-22, of a background
/// GitHub tab's card with an empty frame and a globe: "hm. if the previews dont show up, what's the point?"):
/// when the tab stops being the one its pane shows (``leave(_:delayed:picture:)``), when a page's own leave or
/// hibernation picture is taken, and whenever a hover pictures the tab live (``picture(_:maxPixelSize:live:)``).
/// A flat picture is never kept (the store refuses it), nor an incognito page's (``isOffTheRecord``).
@MainActor public final class TabPictureKeeper {
    public let snapshots: TabSnapshotStore
    /// Whether `key` is an incognito window's page: its pictures never reach the disk.
    public var isOffTheRecord: (String) -> Bool = { _ in false }
    /// A tab pictured live within this long is not written again on a hover (each hover's picture is a new bitmap).
    public static let hoverKeepInterval: TimeInterval = 15
    /// A tab left within this long of its last kept picture is not pictured again (a quick back and forth).
    public static let leaveKeepInterval: TimeInterval = 5
    /// A delayed leave picture (an agent chat, a page tab) waits this long, off the switch's frame.
    public static let leaveDelay: Duration = .milliseconds(250)
    /// Leave pictures in flight, one per tab at a time.
    private var leaving: [String: DemandTimer] = [:]

    public init(snapshots: TabSnapshotStore) { self.snapshots = snapshots }

    /// What a hover shows of `key`: its `live` picture (nil when its content gives none, a flat one included),
    /// kept at most every ``hoverKeepInterval``, else its last known picture.
    public func picture(_ key: String, maxPixelSize: CGSize, live: CGImage?) async -> CGImage? {
        guard let live else { return await snapshots.image(for: key, maxPixelSize: maxPixelSize) }
        keep(live, for: key, olderThan: Self.hoverKeepInterval)
        return live
    }

    /// `key` stops being the tab its pane shows: `picture` (after ``leaveDelay`` when `delayed`) is kept as
    /// its last known one.
    public func leave(_ key: String, delayed: Bool, picture: @escaping @MainActor @Sendable () async -> CGImage?) {
        guard leaving[key] == nil, !recentlyKept(key, within: Self.leaveKeepInterval) else { return }
        let timer = DemandTimer(owner: "tab-picture.leave")
        leaving[key] = timer
        timer.schedule(after: delayed ? Self.leaveDelay : .zero) { @MainActor [weak self] in
            let image = await picture()
            self?.leaving[key] = nil
            if let image { self?.keep(image, for: key) }
        }
    }

    /// Keeps `image` as `key`'s last known picture unless one was kept within `interval`.
    public func keep(_ image: CGImage, for key: String, olderThan interval: TimeInterval = 0) {
        guard !isOffTheRecord(key), !recentlyKept(key, within: interval) else { return }
        snapshots.keep(image, for: key)
    }

    private func recentlyKept(_ key: String, within interval: TimeInterval) -> Bool {
        guard interval > 0, let saved = snapshots.savedAt(key) else { return false }
        return Date().timeIntervalSince(saved) < interval
    }
}
