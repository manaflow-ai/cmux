public import CmuxNextCompat
import os

/// What ``HiddenInternalPages`` reads from its host (`InternalPageHibernation` or `TopPageHost`)
/// and asks it to do when a hidden internal page becomes due for hibernation.
@MainActor
public protocol HiddenInternalPagesHost: AnyObject {
    /// Every currently resident internal page key owned by this host.
    func hiddenInternalPageKeys() -> [String]
    /// Whether `key` is currently visible / rendering on screen. Visible pages never hibernate.
    func internalPageIsVisible(_ key: String) -> Bool
    /// Whether hidden page `key` is safe to release now (provider opted in, off-screen, no unsaved state).
    func internalPageMayHibernate(_ key: String) -> Bool
    /// Whether `key` is pinned (kept awake at normal/warning pressure unless `includesPinnedTabs` is set).
    func internalPagePinned(_ key: String) -> Bool
    /// The monotonic clock hidden durations are measured on (tests inject a manual clock).
    func internalPageClock() -> ContinuousClock.Instant
    /// Releases the hidden page `key`'s web view / renderer while keeping its tab/route identity so the
    /// next show rebuilds it cleanly.
    func releaseInternalPage(_ key: String, cause: String)
}

public extension HiddenInternalPagesHost {
    func internalPagePinned(_ key: String) -> Bool { false }
}

/// Event-driven idle and memory-pressure reaper for hidden internal pages (Settings, History,
/// Bookmarks, Stash, Changelog, Tasks, Task Manager, GitHub, Cloud, Passwords, App Store, etc.).
///
/// Mirrors ``HiddenChatPages``:
/// - keeps the `warmHidden(pressure)` most recently hidden eligible pages warm for `idleRelease`
///   seconds (300 s at `.normal`, 30 s at `.warning`, 0 at `.critical`), so rapid back-and-forth
///   switching stays instant;
/// - releases eligible hidden pages beyond the warm set after `minimumHidden` (10 s), least recently
///   hidden first, bounding steady-state idle WebKit/CEF renderer memory;
/// - releases eligible hidden pages belonging to a hibernated workspace immediately;
/// - never polls: arms at most one one-shot ``WorkspaceHibernationDeadline`` for the next due page
///   and cancels it when nothing is due.
@MainActor
public final class HiddenInternalPages<Host: HiddenInternalPagesHost> {
    /// Minimum seconds a page must remain hidden before idle/cap release (rapid tab switches stay warm).
    public static var minimumHidden: Double { 10 }
    /// Seconds a hidden eligible page in the warm set stays resident at normal memory pressure.
    public static var idleRelease: Double { 300 }
    /// Seconds a hidden eligible page in the warm set stays resident under warning memory pressure.
    public static var idleReleaseUnderWarning: Double { 30 }

    /// Maximum recently-hidden eligible pages kept warm at `pressure`.
    public static func warmHidden(_ pressure: MemoryPressureLevel, normalCapacity: Int) -> Int {
        switch pressure {
        case .normal: return max(normalCapacity, 0)
        case .warning: return min(max(normalCapacity, 0), 1)
        case .critical: return 0
        }
    }

    private weak var host: Host?
    private let deadline: any WorkspaceHibernationDeadline
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.hibernation")

    /// Warm-set capacity at normal memory pressure.
    public let warmCapacity: Int
    /// Configurable idle wait at normal pressure (defaults to ``idleRelease``; tests may override).
    public var idleWait: Double = HiddenInternalPages<Host>.idleRelease
    public private(set) var pressure: MemoryPressureLevel = .normal
    public private(set) var includesPinnedTabs = false
    /// Total internal pages released by this reaper this run.
    public private(set) var releasedCount = 0
    /// True when a future release deadline is armed.
    public var hasDeadline: Bool { deadline.isScheduled }

    private var hiddenAt: [String: ContinuousClock.Instant] = [:]
    private var shown: Set<String> = []
    private var workspaceDue: Set<String> = []

    public init(host: Host, deadline: any WorkspaceHibernationDeadline, warmCapacity: Int = 3) {
        self.host = host
        self.deadline = deadline
        self.warmCapacity = max(warmCapacity, 0)
    }

    // Avoid Swift Release optimizer crash on generic @MainActor isolated deinit (#23050).
    nonisolated deinit {}

    public func stop() {
        deadline.cancel()
        hiddenAt.removeAll()
        shown.removeAll()
        workspaceDue.removeAll()
    }

    public func update(pressure: MemoryPressureLevel, includesPinnedTabs: Bool? = nil) {
        let nextPinned = includesPinnedTabs ?? self.includesPinnedTabs
        guard pressure != self.pressure || nextPinned != self.includesPinnedTabs else { return }
        self.pressure = pressure
        self.includesPinnedTabs = nextPinned
        replan()
    }

    /// Synchronizes visibility for `changed` keys (or all resident keys when `nil`).
    public func sync(_ changed: Set<String>? = nil) {
        guard let host else { return }
        let resident = Set(host.hiddenInternalPageKeys())
        let targets = changed.map { $0.intersection(resident) } ?? resident
        var needsReplan = false
        for key in targets {
            let visible = host.internalPageIsVisible(key)
            if visible != shown.contains(key) || (!visible && hiddenAt[key] == nil) {
                applyVisibility(key, visible: visible, host: host)
                needsReplan = true
            }
        }
        if needsReplan || changed == nil { replan() }
    }

    /// Records a page visibility transition (`visible == true` cancels any pending hibernation).
    public func pageVisibility(_ key: String, visible: Bool) {
        guard let host else { return }
        applyVisibility(key, visible: visible, host: host)
        replan()
    }

    /// Called when a new page view is created: if built hidden (background tab / restored),
    /// starts its hidden clock immediately.
    public func pageBuilt(_ key: String) {
        guard let host else { return }
        if host.internalPageIsVisible(key) {
            shown.insert(key)
            hiddenAt[key] = nil
            workspaceDue.remove(key)
        } else if hiddenAt[key] == nil {
            shown.remove(key)
            hiddenAt[key] = host.internalPageClock()
            replan()
        }
    }

    /// Forgets a closed page.
    public func forget(_ key: String) {
        shown.remove(key)
        hiddenAt[key] = nil
        workspaceDue.remove(key)
        if hiddenAt.isEmpty { deadline.cancel() }
    }

    /// Marks `keys` as belonging to a hibernating workspace and releases every hidden eligible one now.
    public func releaseForWorkspace(_ keys: [String]) {
        guard let host, !keys.isEmpty else { return }
        let resident = Set(host.hiddenInternalPageKeys())
        let now = host.internalPageClock()
        var added = false
        for key in keys where resident.contains(key) {
            if host.internalPageIsVisible(key) { continue }
            workspaceDue.insert(key)
            if hiddenAt[key] == nil { hiddenAt[key] = now }
            shown.remove(key)
            added = true
        }
        if added { replan() }
    }

    private func applyVisibility(_ key: String, visible: Bool, host: Host) {
        if visible {
            shown.insert(key)
            hiddenAt[key] = nil
            workspaceDue.remove(key)
        } else {
            shown.remove(key)
            if hiddenAt[key] == nil { hiddenAt[key] = host.internalPageClock() }
        }
    }

    private var idleThreshold: Double {
        switch pressure {
        case .normal: return max(idleWait, Self.minimumHidden)
        case .warning: return max(min(idleWait, Self.idleReleaseUnderWarning), Self.minimumHidden)
        case .critical: return 0
        }
    }

    private func mayRelease(_ key: String, host: Host) -> Bool {
        guard !host.internalPageIsVisible(key), host.internalPageMayHibernate(key) else { return false }
        if host.internalPagePinned(key), !includesPinnedTabs, pressure != .critical { return false }
        return true
    }

    /// Releases every due hidden internal page (least recently hidden first) and arms one deadline
    /// for the next page to become due.
    public func replan() {
        guard let host else {
            deadline.cancel()
            return
        }
        let residentList = host.hiddenInternalPageKeys()
        let resident = Set(residentList)
        hiddenAt = hiddenAt.filter { resident.contains($0.key) }
        shown = shown.filter { resident.contains($0) }
        workspaceDue = workspaceDue.filter { resident.contains($0) }

        let now = host.internalPageClock()
        for key in residentList where !shown.contains(key) && hiddenAt[key] == nil {
            if host.internalPageIsVisible(key) {
                shown.insert(key)
            } else {
                hiddenAt[key] = now
            }
        }

        // Oldest-hidden first (deterministic tie-break on key).
        let eligible = hiddenAt
            .filter { mayRelease($0.key, host: host) }
            .sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }

        let warmCount = Self.warmHidden(pressure, normalCapacity: warmCapacity)
        let warmPool = eligible.filter { !workspaceDue.contains($0.key) }
        let warmKeys = Set(warmPool.suffix(warmCount).map(\.key))

        let threshold = idleThreshold
        var nextDelay: Double?

        for (key, since) in eligible {
            // Re-verify live visibility before releasing in case a previous callback changed state.
            guard !host.internalPageIsVisible(key), host.internalPageMayHibernate(key) else { continue }
            let hiddenSeconds = max((now - since).seconds, 0)
            let forWorkspace = workspaceDue.contains(key)
            let isCritical = pressure == .critical
            let inWarmSet = warmKeys.contains(key)
            let wait: Double = if forWorkspace || isCritical {
                0
            } else if inWarmSet {
                threshold
            } else {
                Self.minimumHidden
            }

            if hiddenSeconds >= wait {
                let hiddenInt = Int(hiddenSeconds)
                let cause: String = if forWorkspace {
                    "workspace-idle hidden=\(hiddenInt)s"
                } else if isCritical {
                    "memory-pressure=critical hidden=\(hiddenInt)s"
                } else if !inWarmSet {
                    "warm-cap hidden=\(hiddenInt)s"
                } else if pressure == .warning {
                    "memory-pressure=warning hidden=\(hiddenInt)s"
                } else {
                    "idle-timeout hidden=\(hiddenInt)s"
                }
                hiddenAt[key] = nil
                workspaceDue.remove(key)
                host.releaseInternalPage(key, cause: cause)
                releasedCount += 1
            } else {
                let remaining = wait - hiddenSeconds
                nextDelay = min(nextDelay ?? .infinity, remaining)
            }
        }

        if let nextDelay, nextDelay.isFinite {
            deadline.schedule(after: .seconds(max(nextDelay, 0.001))) { @MainActor [weak self] in
                self?.replan()
            }
        } else {
            deadline.cancel()
        }
    }
}
