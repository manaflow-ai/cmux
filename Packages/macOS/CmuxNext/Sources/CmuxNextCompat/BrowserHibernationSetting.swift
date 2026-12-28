import Foundation

/// `browser.hibernation` and its companions in cmux.json: when hidden
/// browser pages hibernate (their engine page is closed to free memory and
/// recreated with its history when selected).
public nonisolated struct BrowserHibernationSetting: Sendable, Hashable {
    public enum Mode: Sendable, Hashable {
        case off
        /// After 30 minutes hidden (later for a tab the person keeps coming back to); earlier
        /// under memory pressure.
        case moderate
        /// After 10 minutes hidden; every eligible hidden page under pressure.
        case aggressive
        /// After this many minutes hidden.
        case minutes(Double)
    }

    public var mode: Mode
    /// Hosts that never hibernate: `example.com` (and its subdomains) or
    /// `*.example.com` (subdomains only).
    public var exclusions: [String]
    /// Pinned tabs hibernate too (default false: pinned tabs stay loaded).
    public var includesPinnedTabs: Bool
    /// Seconds hidden before a page freezes; nil never freezes. Pinned
    /// tabs (unless `includesPinnedTabs`) and exclusions stay awake.
    public var freezeSeconds: Double?
    /// Tabs on each side of each pane's shown tab that stay awake (0 turns it off).
    public var neighborRadius: Int
    /// The whole numbers `browser.keepNeighborTabsAwake` accepts (0...3).
    public static let neighborRadii = 0...3
    /// Hidden pages are discarded on their own (the timeout, memory pressure). False unless
    /// cmux.json sets `browser.hibernation`: a discarded page reloads when it wakes, so by
    /// default hidden pages only freeze, which keeps their state.
    public var discardsAutomatically: Bool
    /// A rest on a tab or a workspace row wakes the pages its click would show (hover preload).
    public var wakesOnHover: Bool

    public init(mode: Mode, exclusions: [String] = [],
                includesPinnedTabs: Bool = false,
                freezeSeconds: Double? = 30,
                neighborRadius: Int = 1,
                discardsAutomatically: Bool = true, wakesOnHover: Bool = false) {
        self.mode = mode
        self.wakesOnHover = wakesOnHover
        self.discardsAutomatically = discardsAutomatically
        self.exclusions = exclusions
        self.includesPinnedTabs = includesPinnedTabs
        self.freezeSeconds = freezeSeconds
        self.neighborRadius = neighborRadius
    }

    /// No `browser.hibernation` in cmux.json: hidden pages freeze and are never discarded on their own.
    public static let fallback = BrowserHibernationSetting(mode: .moderate, discardsAutomatically: false)

    public var isEnabled: Bool { mode != .off }

    /// Minutes hidden before a page hibernates; nil when off.
    public var hiddenMinutes: Double? {
        switch mode {
        case .off: nil
        case .moderate: 30
        case .aggressive: 10
        case .minutes(let minutes): minutes
        }
    }

    /// True when `host` matches an exclusion.
    public func excludes(host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return exclusions.contains { pattern in
            let pattern = pattern.lowercased()
            if pattern.hasPrefix("*.") { return host.hasSuffix(String(pattern.dropFirst(1))) }
            return host == pattern || host.hasSuffix("." + pattern)
        }
    }
}
