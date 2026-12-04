import Foundation

/// One runtime variant switch of a DEV build: where two lanes build the same thing differently, the
/// combined build carries both and this picks one, live, with no relaunch.
///
/// A switch is a String in `UserDefaults.standard` under `devswitch.<name>`. Feature code reads it with
/// `@AppStorage("devswitch.<name>")` or `UserDefaults.standard.string(forKey:)` and treats a missing or
/// unknown value as its default, so a build without the switch's catalog entry still works.
///
/// It is set from Settings > Developer > Switches, the `cmux-dev://switch?name=&value=` link
/// (``DevSwitchCommand``) and `cmux-next-ios/scripts/switch.sh`. DEBUG and Demo builds only: a build
/// without the Developer page parses no such link and removes every stored switch at launch
/// (``DeveloperOptions/removeStoredValues(from:)``).
public struct DevSwitch: Sendable, Hashable, Identifiable {
    /// One value the switch can take and its short label in the picker.
    public struct Option: Sendable, Hashable, Identifiable {
        public let value: String
        public let label: String
        public var id: String { value }
    }

    /// Dotted name, e.g. `tabs.history`; the key is `devswitch.<name>`.
    public let name: String
    /// The picker's title.
    public let title: String
    /// The allowed values, in picker order.
    public let options: [Option]
    /// The value feature code uses when nothing (or something unknown) is stored.
    public let defaultValue: String

    public init(_ name: String, title: String, default defaultValue: String, _ options: KeyValuePairs<String, String>) {
        self.name = name
        self.title = title
        self.defaultValue = defaultValue
        self.options = options.map { Option(value: $0.key, label: $0.value) }
    }

    public var id: String { name }
    /// The `UserDefaults` key: `devswitch.<name>`.
    public var key: String { DevSwitches.key(name) }

    /// Whether `value` is one of the switch's options.
    public func allows(_ value: String) -> Bool { options.contains { $0.value == value } }

    /// The value in effect: the stored one when the switch allows it, else the default.
    public func current(in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: key).flatMap { allows($0) ? $0 : nil } ?? defaultValue
    }

    /// The label of `value` (the value itself when the switch has no such option).
    public func label(of value: String) -> String { options.first { $0.value == value }?.label ?? value }
}

/// The catalog of known switches and the operations every entry point shares.
public enum DevSwitches {
    /// The catalog: what Settings > Developer > Switches lists and `switch.sh list` prints.
    /// Adding a switch is one entry here (name, title, default, then value: label pairs);
    /// feature code reads `devswitch.<name>` on its own.
    public static let all: [DevSwitch] = [
        // Where a workspace's chrome sits around its top bar: one toolbar at the top (the page's
        // ‹ › dock under Back) or the bottom thumb row (CmuxTabsKit `controlsEdge`; WorkspaceScreen
        // reads it); the grid's bottom bar stays in both. Release builds default to bottom in code.
        DevSwitch("shell.toolbarPlacement", title: "Toolbar Placement", default: "top", [
            "top": "Top", "bottom": "Bottom (thumb row)",
        ]),
        // Where a web tab's page back and forward live (CmuxTabsKit `TabsKitHistoryStyle`; the Thumb Dock ships).
        DevSwitch("tabs.history", title: "Tab History", default: "dock", [
            "dock": "Thumb Dock", "today": "Today", "split": "Split Back", "address": "Address Pill", "hold": "Hold Back",
        ]),
        // Neighbor tabs stay live while sliding between tabs, or show snapshots.
        DevSwitch("tabs.liveNeighbors", title: "Live Neighbor Tabs", default: "on", [
            "on": "On", "off": "Off (snapshots)",
        ]),
        // The new-tab chip opens a menu, or the old chip that stops at the last tab.
        DevSwitch("tabs.newTabMenu", title: "New Tab Menu", default: "on", [
            "on": "Chip menu", "off": "Old chip (stops at last tab)",
        ]),
        // A pick in the New Tab menu opens its tab here at once and the Mac's tab takes it over,
        // or waits for the Mac's tab (WorkspaceTabsSource.newTabNowKey; paged strip lane).
        DevSwitch("tabs.newTabNow", title: "Instant New Tab", default: "on", [
            "on": "Open at once", "off": "Wait for the Mac",
        ]),
        // One gesture to any tab of the strip, the last tab and New Tab included (CmuxTabsKit
        // `TabsKitQuickSlide`; WorkspaceScreen reads it). Release builds default to off in code.
        DevSwitch("tabs.quickSlide", title: "Quick Slide", default: "dock", [
            "dock": "Fisheye dock", "scrub": "Hold-and-scrub strip", "rail": "Edge index rail",
            "drop": "Pull-down tab drawer", "fling": "Momentum fling", "off": "Off",
        ]),
        // Settings > Appearance's Light / Dark / System cards (AppearanceCardStyle, I39): today's, or one of
        // cmux's own directions; release builds ignore the switch and draw today's.
        DevSwitch("settings.appearanceCards", title: "Appearance Cards", default: "current", [
            "current": "Current", "prompt": "Prompt", "workspace": "Workspace", "chevron": "Chevron",
            "type": "Type", "glass": "Glass",
        ]),
        // Plans, prices and StoreKit (BillingGate): off as v1 ships; release builds ignore the switch.
        DevSwitch("billing.enabled", title: "Billing", default: "off", [
            "off": "Off (as v1 ships)", "on": "On (plans and StoreKit)",
        ]),
        // The Feed tab, its routes and its loads (FeedGate): hidden by default; release builds ignore the switch.
        FeedGate.devSwitch,
        // The agent chat gallery (CmuxMobileAgentChat `AgentChatGalleryRoot`): every chat card and state on
        // fixed transcripts, opened at launch instead of the app (its Turn Off button leaves it).
        DevSwitch("chat.gallery", title: "Agent Chat Gallery", default: "off", [
            "off": "Off", "on": "On (opens at launch)",
        ]),
        // The spinners (CmuxSpinner): one style for every role, or Per role (each `ui.spinner.<role>`
        // below). Applies live to every SwiftUI spinner on screen; a UIKit one reads it when it starts.
        DevSwitch("ui.spinner", title: "Spinner (all roles)", default: "auto", [
            "auto": "Per role", "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)",
            "classic": "Classic (before)",
        ]),
        // Each role's style (CmuxSpinner `CmuxSpinnerRole`: its cases, and each default is the role's
        // `standard`).
        spinnerRole("page", title: "Spinner: page loading", default: "spokes"),
        spinnerRole("inline", title: "Spinner: inline", default: "spokes"),
        spinnerRole("button", title: "Spinner: button", default: "arc"),
        spinnerRole("thinking", title: "Spinner: agent thinking", default: "dots"),
        spinnerRole("connecting", title: "Spinner: connecting", default: "arc"),
    ]

    /// One spinner role's switch, `ui.spinner.<role>`.
    private static func spinnerRole(_ role: String, title: String, default value: String) -> DevSwitch {
        DevSwitch("ui.spinner.\(role)", title: title, default: value, [
            "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
        ])
    }

    public static let keyPrefix = "devswitch."

    /// `devswitch.<name>`.
    public static func key(_ name: String) -> String { keyPrefix + name }

    /// The catalog entry called `name`.
    public static func named(_ name: String) -> DevSwitch? { all.first { $0.name == name } }

    /// A switch name: letters, digits, `.`, `_`, `-`, starting with a letter or digit, at most 64.
    public static func isValidName(_ name: String) -> Bool { matches(name, first: true) }

    /// A switch value: letters, digits, `.`, `_`, `-`, at most 64.
    public static func isValidValue(_ value: String) -> Bool { matches(value, first: false) }

    private static func matches(_ text: String, first: Bool) -> Bool {
        guard (1...64).contains(text.count), text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) })
        else { return false }
        return !first || text.first!.isLetter || text.first!.isNumber
    }

    /// What applying a command did, for the log and the link's caller.
    public enum Outcome: Equatable, Sendable {
        case set(name: String, value: String)
        case reset(name: String)
        case resetAll(count: Int)
        /// A catalog switch refused a value it does not list; nothing changed.
        case refused(name: String, value: String)
    }

    /// Applies `command` to `defaults`. A catalog switch takes only its listed values; a name the
    /// catalog does not list (a lane's switch before its entry lands) takes any valid value.
    @discardableResult
    public static func apply(_ command: DevSwitchCommand, to defaults: UserDefaults = .standard) -> Outcome {
        switch command {
        case let .set(name, value):
            if let known = named(name), !known.allows(value) { return .refused(name: name, value: value) }
            defaults.set(value, forKey: key(name))
            return .set(name: name, value: value)
        case let .reset(name):
            defaults.removeObject(forKey: key(name))
            return .reset(name: name)
        case .resetAll:
            let keys = storedKeys(in: defaults)
            for key in keys { defaults.removeObject(forKey: key) }
            return .resetAll(count: keys.count)
        }
    }

    /// Every `devswitch.` key stored in `defaults`' own domain (catalog or not), sorted.
    public static func storedKeys(in defaults: UserDefaults) -> [String] {
        defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(keyPrefix) }.sorted()
    }

    /// Stored switches the catalog does not list (name, value): shown on the Switches page so a
    /// value set for another lane's switch is visible and can be reset.
    public static func uncataloged(in defaults: UserDefaults) -> [(name: String, value: String)] {
        storedKeys(in: defaults).compactMap { key in
            let name = String(key.dropFirst(keyPrefix.count))
            guard named(name) == nil, let value = defaults.string(forKey: key) else { return nil }
            return (name, value)
        }
    }

    /// Keys the switches replaced, moved to their switch once (DEBUG launch): an earlier build's
    /// pick survives the update.
    static let legacyKeys: [(old: String, name: String)] = [("tabs-history-style", "tabs.history")]

    /// Moves legacy keys into their switches and launch arguments (`-devswitch.tabs.history today`,
    /// how UI tests pick a variant) out of the argument domain into the app's own defaults, so a
    /// later link or Settings pick is not hidden behind the launch value. Called once at DEBUG launch.
    public static func prepareAtLaunch(_ defaults: UserDefaults = .standard) {
        migrateLegacyKeys(defaults)
        storeLaunchArguments(defaults)
    }

    /// Moves each legacy key's value to its switch (a value already on the switch wins).
    static func migrateLegacyKeys(_ defaults: UserDefaults) {
        for (old, name) in legacyKeys {
            if let value = defaults.string(forKey: old) {
                if defaults.object(forKey: key(name)) == nil { defaults.set(value, forKey: key(name)) }
                defaults.removeObject(forKey: old)
            }
        }
    }

    /// Stores launch-argument switches and takes them out of the (process-wide) argument domain.
    static func storeLaunchArguments(_ defaults: UserDefaults) {
        let split = splitLaunchArguments(defaults.volatileDomain(forName: UserDefaults.argumentDomain))
        guard !split.switches.isEmpty else { return }
        // A volatile domain is replaced whole: setting a name that is already set is refused.
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(split.remaining, forName: UserDefaults.argumentDomain)
        for (key, value) in split.switches { defaults.set(value, forKey: key) }
    }

    /// The launch arguments' switches (`devswitch.*` with a String value) and every other argument.
    /// Pure, so it is tested without the process-wide argument domain.
    static func splitLaunchArguments(_ arguments: [String: Any]) -> (switches: [String: String], remaining: [String: Any]) {
        var switches: [String: String] = [:]
        var remaining = arguments
        for (key, value) in arguments where key.hasPrefix(keyPrefix) {
            remaining.removeValue(forKey: key)
            if let value = value as? String { switches[key] = value }
        }
        return (switches, remaining)
    }
}

/// `cmux-dev://switch?…`: sets or resets switches (``DevSwitches``). DEBUG and Demo builds act on it
/// (`OpenedURL`); other builds open nothing for it.
///
/// - `cmux-dev://switch?name=tabs.history&value=today` sets one switch.
/// - `cmux-dev://switch?name=tabs.history&reset=1` returns one switch to its default.
/// - `cmux-dev://switch?reset=1` returns every switch to its default.
public enum DevSwitchCommand: Equatable, Sendable {
    case set(name: String, value: String)
    case reset(name: String)
    case resetAll

    public static let scheme = "cmux-dev"
    public static let host = "switch"

    /// The command `url` names; nil for any other URL, an unknown parameter, a malformed name or
    /// value, or a set and a reset in one link.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == Self.host,
              url.path.isEmpty || url.path == "/",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var name: String?, value: String?, reset: String?
        for item in components.queryItems ?? [] {
            switch item.name {
            case "name" where name == nil: name = item.value ?? ""
            case "value" where value == nil: value = item.value ?? ""
            case "reset" where reset == nil: reset = item.value ?? ""
            default: return nil
            }
        }
        if let name, !DevSwitches.isValidName(name) { return nil }
        switch (name, value, reset) {
        case let (name?, value?, nil):
            guard DevSwitches.isValidValue(value) else { return nil }
            self = .set(name: name, value: value)
        case let (name?, nil, "1"?):
            self = .reset(name: name)
        case (nil, nil, "1"?):
            self = .resetAll
        default:
            return nil
        }
    }

    /// The link for this command.
    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        switch self {
        case let .set(name, value): components.queryItems = [.init(name: "name", value: name), .init(name: "value", value: value)]
        case let .reset(name): components.queryItems = [.init(name: "name", value: name), .init(name: "reset", value: "1")]
        case .resetAll: components.queryItems = [.init(name: "reset", value: "1")]
        }
        return components.url!
    }
}
