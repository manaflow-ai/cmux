/// `browser.hibernation` and its companions in cmux.json: when hidden
/// browser pages hibernate (their engine page is closed to free memory and
/// recreated with its history when selected).
///
/// ```jsonc
/// "browser": {
///   "hibernation": "moderate",        // "off" | "moderate" | "aggressive" | minutes (number)
///   "hibernationExclusions": ["mail.google.com", "*.example.com"],
///   "hibernatePinnedTabs": false,
///   "freezeHiddenTabs": 30,          // "off" | seconds (number)
///   "keepNeighborTabsAwake": 1,      // 0...3 tabs on each side of the shown tab
///   "wakeTabsOnHover": false         // a rest on a tab or a workspace row wakes its pages
/// }
/// ```
///
/// "off" disables it completely, including under memory pressure.
///
/// A discard reloads the page when it wakes: it loses its scroll, form state and script state,
/// and a page behind a login or a sudo prompt can come back signed out ("why does cmux-next's
/// browser keep refreshing and reloading?", Leo 2026-10-26). So hidden pages only freeze by
/// default; they are discarded on their own (after the timeout or under memory pressure) only
/// once cmux.json sets `browser.hibernation` (`discardsAutomatically`). The person's Hibernate
/// Tab discards whatever the setting.
///
/// `freezeHiddenTabs` is separate: a hidden Chromium or WebKit page freezes (its timers,
/// tasks and rendering stop; it keeps its memory and state) after that many
/// seconds, and thaws when shown. It saves power, not memory.
/// `keepNeighborTabsAwake` keeps that many tabs on each side of each pane's
/// shown tab (wrapping, as Ctrl-Tab does) unfrozen and loaded, so a switch to
/// a nearby tab is instant; memory pressure and Low Power Mode reduce it to 0.
/// `wakeTabsOnHover` (off by default) wakes the pages a click would show once the pointer rests
/// on a tab or a workspace row (plans/cmux-next/hover-preload-DESIGN.md).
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
    /// The whole numbers `browser.keepNeighborTabsAwake` accepts (`neighborRadiusRange`).
    public static let neighborRadii = Int(neighborRadiusRange.lowerBound)...Int(neighborRadiusRange.upperBound)
    /// Hidden pages are discarded on their own (the timeout, memory pressure). False unless
    /// cmux.json sets `browser.hibernation`: a discarded page reloads when it wakes, so by
    /// default hidden pages only freeze, which keeps their state.
    public var discardsAutomatically: Bool
    /// A rest on a tab or a workspace row wakes the pages its click would show (hover preload).
    public var wakesOnHover: Bool

    /// The defaults are schemas/settings/source/browser.json's (SettingsSchema+Browser.generated.swift).
    public init(mode: Mode, exclusions: [String] = BrowserHibernationSetting.exclusionsDefault,
                includesPinnedTabs: Bool = BrowserHibernationSetting.includesPinnedTabsDefault,
                freezeSeconds: Double? = BrowserHibernationSetting.freezeSecondsDefault,
                neighborRadius: Int = Int(BrowserHibernationSetting.neighborRadiusDefault),
                discardsAutomatically: Bool = true, wakesOnHover: Bool = BrowserHibernationSetting.wakesOnHoverDefault) {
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

    /// The value written to `browser.hibernation`.
    public var configValue: JSONValue {
        switch mode {
        case .off: .string("off")
        case .moderate: .string("moderate")
        case .aggressive: .string("aggressive")
        case .minutes(let minutes): .number(minutes)
        }
    }

    /// The setting with `host` added to the exclusions ("Never Hibernate This Site"), lowercased;
    /// unchanged when an exclusion already matches it or there is no host (Rust
    /// `browser.hibernation_add_exclusion`, cmux-config app_ops/section_reads.rs).
    public func addingExclusion(host: String?) -> BrowserHibernationSetting {
        let reply = SettingsRust.answer("browser.hibernation_add_exclusion",
                                        ["exclusions": .array(exclusions.map(JSONValue.string)), "host": host.map(JSONValue.string) ?? .null])
        guard let list = reply["exclusions"]?.arrayValue else { return self }
        var setting = self
        setting.exclusions = list.compactMap(\.stringValue)
        return setting
    }

    /// True when `host` matches an exclusion.
    public func excludes(host: String?) -> Bool {
        guard let host, !host.isEmpty, !exclusions.isEmpty else { return false }
        let hostUTF8 = host.utf8
        var hostIsASCII = true
        for byte in hostUTF8 where byte >= 0x80 {
            hostIsASCII = false
            break
        }
        var loweredHost: String?
        for pattern in exclusions {
            let pUTF8 = pattern.utf8
            var patternIsASCII = true
            for byte in pUTF8 where byte >= 0x80 {
                patternIsASCII = false
                break
            }
            if hostIsASCII && patternIsASCII {
                if pUTF8.count >= 2 && pUTF8[pUTF8.startIndex] == 0x2A && pUTF8[pUTF8.index(after: pUTF8.startIndex)] == 0x2E {
                    let suffixStart = pUTF8.index(after: pUTF8.startIndex)
                    if Self.asciiHasSuffixIgnoreCase(hostUTF8, suffix: pUTF8[suffixStart...]) {
                        return true
                    }
                } else if Self.asciiEqualsIgnoreCase(hostUTF8, pUTF8)
                    || Self.asciiHasDotSuffixIgnoreCase(hostUTF8, suffix: pUTF8) {
                    return true
                }
            } else {
                let lh: String
                if let cached = loweredHost {
                    lh = cached
                } else {
                    lh = host.lowercased()
                    loweredHost = lh
                }
                let lp = pattern.lowercased()
                if lp.hasPrefix("*.") {
                    if lh.hasSuffix(String(lp.dropFirst(1))) { return true }
                } else if lh == lp || lh.hasSuffix("." + lp) {
                    return true
                }
            }
        }
        return false
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func asciiEqualsIgnoreCase(_ a: String.UTF8View, _ b: String.UTF8View) -> Bool {
        guard a.count == b.count else { return false }
        var i = a.startIndex
        var j = b.startIndex
        while i < a.endIndex {
            if asciiLower(a[i]) != asciiLower(b[j]) { return false }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        return true
    }

    private static func asciiHasSuffixIgnoreCase(_ text: String.UTF8View, suffix: Substring.UTF8View) -> Bool {
        let sCount = suffix.count
        guard text.count >= sCount else { return false }
        var i = text.index(text.endIndex, offsetBy: -sCount)
        var j = suffix.startIndex
        while j < suffix.endIndex {
            if asciiLower(text[i]) != asciiLower(suffix[j]) { return false }
            text.formIndex(after: &i)
            suffix.formIndex(after: &j)
        }
        return true
    }

    private static func asciiHasDotSuffixIgnoreCase(_ text: String.UTF8View, suffix: String.UTF8View) -> Bool {
        let needed = suffix.count + 1
        guard text.count >= needed else { return false }
        var i = text.index(text.endIndex, offsetBy: -needed)
        guard text[i] == 0x2E else { return false }
        text.formIndex(after: &i)
        var j = suffix.startIndex
        while j < suffix.endIndex {
            if asciiLower(text[i]) != asciiLower(suffix[j]) { return false }
            text.formIndex(after: &i)
            suffix.formIndex(after: &j)
        }
        return true
    }

    /// Parses the `browser` section (Rust `browser.hibernation`, cmux-config app_ops/section_reads.rs).
    /// Missing keys are defaults with no diagnostic; bad values are defaults plus a diagnostic.
    static func parse(_ root: JSONValue) -> (BrowserHibernationSetting, [SettingsDiagnostic]) {
        let reply = SettingsRust.answer("browser.hibernation", ["root": root])
        let diagnostics = (reply["diagnostics"]?.arrayValue ?? []).compactMap { item -> SettingsDiagnostic? in
            guard let path = item["path"]?.stringValue, let message = item["message"]?.stringValue else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path, message: message)
        }
        var setting = fallback
        switch reply["mode"]?.stringValue {
        case "off": setting.mode = .off
        case "aggressive": setting.mode = .aggressive
        case "minutes": setting.mode = .minutes(reply["hidden_minutes"]?.doubleValue ?? 30)
        default: setting.mode = .moderate
        }
        if let list = reply["exclusions"]?.arrayValue { setting.exclusions = list.compactMap(\.stringValue) }
        setting.includesPinnedTabs = reply["includes_pinned_tabs"]?.boolValue ?? setting.includesPinnedTabs
        if let freeze = reply["freeze_seconds"] { setting.freezeSeconds = freeze.doubleValue }
        setting.neighborRadius = reply["neighbor_radius"]?.doubleValue.flatMap { Int(exactly: $0) } ?? setting.neighborRadius
        setting.discardsAutomatically = reply["discards_automatically"]?.boolValue ?? false
        setting.wakesOnHover = reply["wakes_on_hover"]?.boolValue ?? setting.wakesOnHover
        return (setting, diagnostics)
    }
}
