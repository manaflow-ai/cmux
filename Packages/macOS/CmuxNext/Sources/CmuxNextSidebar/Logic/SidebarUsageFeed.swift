public import AppKit

/// What the footer's usage readout asks the app for (`AppServices+SidebarUsageHost`): acpmux's
/// `_acpmux/accounts/usage` reply, and Settings > Usage on a click.
@MainActor
public protocol SidebarUsageHost: AnyObject {
    /// The raw `_acpmux/accounts/usage` reply; nil when acpmux did not answer (an older daemon, none running).
    func sidebarUsageRead() async -> Data?
    /// Opens Settings > Usage.
    func sidebarUsageOpen()
}

/// Keeps one sidebar's usage readout fed (Leo 2026-12-10: "the bottom left i wanted the usage as an option"). acpmux
/// reads and labels every signed-in Claude and Codex account in Rust (`server/accounts/summary.rs`); this only asks
/// and hands the answer on. It asks when the pointer comes over the sidebar (its chrome reveal) and when it enters
/// the readout, at most once a minute (acpmux keeps a Codex read for a minute too), never on a timer
/// of its own: a Codex read starts one short-lived app-server. With the readout hidden it asks nothing; a failed
/// read keeps what is shown.
@MainActor
public final class SidebarUsageFeed {
    /// A read this recent answers again.
    public static let fresh: TimeInterval = 60

    /// The readout it feeds (the sidebar places it).
    public let view = SidebarUsageView()
    weak var host: SidebarUsageHost?
    /// Where an answer goes (the sidebar's ``SidebarView/usage``).
    var apply: ((SidebarUsage) -> Void)?
    /// Whether the readout may show now; nothing is read while it may not.
    var shows: () -> Bool = { true }
    private var lastRead: Date?
    private var reading = false
    /// Reads finished, for tests.
    private(set) var reads = 0

    public init() {}

    /// Reads usage again unless a read is running, the last one is under a minute old (`force` skips that), or the
    /// readout is hidden.
    public func refresh(force: Bool = false, now: Date = Date()) {
        guard !reading, let host, shows() else { return }
        if !force, let lastRead, now.timeIntervalSince(lastRead) < Self.fresh { return }
        reading = true
        Task { [weak self, weak host] in
            let data = await host?.sidebarUsageRead()
            guard let self else { return }
            reading = false
            lastRead = Date()
            reads += 1
            if let read = data.flatMap(SidebarUsage.decode) { apply?(read) }
        }
    }
}
