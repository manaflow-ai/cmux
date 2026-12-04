public import AppKit
public import CmuxNextDesignTokens

/// In-tree Chromium pages (plans/cmux-next/in-tree-pages.md): the mode in which a Chromium page's own view
/// (`RenderWidgetHostViewCocoa`) is a subview of its pane in the cmux window, so no page, overlay or divider catcher
/// is a window of its own.
///
/// One switch for the whole process, decided once at launch (``latch(fileOverride:environment:)``) and never
/// again, so no page is ever in a mixed state: a change applies at the next launch.
///
/// - ``isRequested``: the switch, from `CMUX_IN_TREE_PAGES` (`1` or `0`, for benches), else the Debug Settings file's
///   `browser.inTreePages`, else off (awaits off-main compositor `cmux-page-thread=all`, fork API 41). A build without
///   Debug Settings (Release, RC) reads no file, so only `CMUX_IN_TREE_PAGES=1` turns it on there.
/// - ``isActive``: requested, and the loaded engine reported the fork's in-tree API (API 39). Until it does, and with
///   an older engine, pages are child windows (``engine`` says why) and every window-side part takes today's path too.
///
/// What reads it: the overlay host (in-window overlays, no `OverlayHostPanel`), the divider handles (scroll goes to the
/// pane beside the divider), the window's responder gate (``InTreePageFocus``), and the browser (pages in the tree).
@MainActor
public final class InTreePages {
    /// The process's one mode.
    public static let shared = InTreePages()

    init() {}

    /// Whether the engine can host pages in the tree.
    public enum Engine: Equatable, Sendable {
        /// Chromium has not loaded yet: no page exists, and nothing in-tree runs (``isActive`` is false).
        case unknown
        /// The engine has the in-tree calls (fork API 39).
        case supported
        /// The engine lacks them (the reason, for `debug.cef`): pages stay child windows.
        case unsupported(String)
    }

    public static let section = TunableSection(id: "browserInTree", title: "Chromium In-Tree Pages",
                                               symbol: "rectangle.inset.filled", order: 44)

    /// The Debug Settings switch. Read once at launch: a change applies at the next launch.
    /// The switch's Debug Settings key, readable off the main actor (the launch reads the file before the store).
    public nonisolated static let key = "browser.inTreePages"

    /// The switch's default is this build's own decision without a file override (the environment, else Off until
    /// off-main compositor `cmux-page-thread=all`, fork API 41), so the row shows the mode the build runs in: Off,
    /// or On under `CMUX_IN_TREE_PAGES=1`, and a file override still differs from it (the row's dot, Reset).
    public static let tunable = Tunable<Bool>(
        descriptor: TunableDescriptor(
            key: key, section: section, label: "Pages in the window's view tree",
            help: "Chromium pages draw as views inside their pane, with overlays and dividers as plain views: no page, overlay or divider windows. Applies at the next launch. Needs fork API 39; an older engine keeps child-window pages. The default is Off pending off-main compositor support (fork API 41); CMUX_IN_TREE_PAGES=1 turns it on.",
            kind: .bool, defaultSource: .derived { .bool(InTreePages.shared.buildDefault) }, codeName: "InTreePages.tunable",
            // Latched once at launch (`latch`, which reads the file through `settledOverride`): Debug Settings shows
            // "Needs relaunch" and `debug.tunables` reports `applies: false` for a change this launch did not take.
            readCadence: .launch),
        defaultValue: false)

    public static var all: [TunableDescriptor] { [tunable.descriptor] }

    /// The environment variable that decides the switch before the Debug Settings file (`1` or `0`).
    public nonisolated static let environmentKey = "CMUX_IN_TREE_PAGES"

    /// The latched switch; nil until ``latch(fileOverride:environment:)`` (or the first read) ran.
    private var latched: Bool?
    /// What this build decides with no file override (the environment, else Off): the switch row's default.
    public private(set) var buildDefault = false
    /// Where the latched value came from: `environment`, `file` or `default`.
    public private(set) var source = "default"
    /// The engine's support, once Chromium loaded.
    public private(set) var engine = Engine.unknown
    /// Who may give an in-tree page the keyboard: the grants the browser opens around its own focus call and the
    /// window's responder gate reads inside it (one per process, so both see the same grants), and its counters.
    public let focus = InTreePageFocus()
    /// How often each path that in-tree pages retire still acted while the mode was on (`debug.focus` `in_tree_guards`).
    public let guards = InTreeRetiredGuards()

    /// Decides the switch for this launch. The first call wins; later calls change nothing.
    ///
    /// - Parameters:
    ///   - fileOverride: `browser.inTreePages` as the Debug Settings file holds it at launch (nil: no override).
    ///   - environment: The process environment.
    public func latch(fileOverride: Bool?, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard latched == nil else { return }
        buildDefault = Self.decide(fileOverride: nil, environment: environment).0
        let (value, from) = Self.decide(fileOverride: fileOverride, environment: environment)
        latched = value
        source = from
    }

    /// The file override ``latch(fileOverride:environment:)`` takes at launch: the Debug Settings file's
    /// `browser.inTreePages`, read only with dev tools (DEV and NIGHTLY, ``DevTools``). A Release or RC build reads no
    /// file, so it runs child-window pages unless `CMUX_IN_TREE_PAGES=1` is in its environment.
    public nonisolated static func launchFileOverride(devTools: Bool, file: URL?) -> Bool? {
        devTools ? fileOverride(file) : nil
    }

    /// `browser.inTreePages` as the Debug Settings file `url` holds it at launch (nil without an override): the launch
    /// read of the store that `url` activated (``TunableStore/settledOverride(_:)``, the read a launch-time setting
    /// takes; it reads the file itself only while the store's own load of it is still pending).
    public nonisolated static func fileOverride(_ url: URL?) -> Bool? {
        guard url != nil else { return nil }
        return TunableStore.shared.settledOverride(key).flatMap(Bool.init(tunableValue:))
    }

    /// The decision ``latch(fileOverride:environment:)`` makes, without latching it (tests).
    public nonisolated static func decide(fileOverride: Bool?, environment: [String: String]) -> (Bool, String) {
        switch environment[Self.environmentKey] {
        case "1", "true", "on": return (true, "environment")
        case "0", "false", "off": return (false, "environment")
        default: break
        }
        if let fileOverride { return (fileOverride, "file") }
        // Default Off until off-main compositor (`cmux-page-thread=all`, fork API 41).
        return (false, "default")
    }

    /// Whether the switch is on for this launch (latched at the first read when nothing latched it before).
    public var isRequested: Bool {
        if let latched { return latched }
        latch(fileOverride: nil)
        return latched ?? false
    }

    /// Whether pages are in the tree in this process: requested, and the loaded engine has the calls. Until Chromium
    /// loads and reports its support (``engineResolved(_:)``) nothing in-tree runs, so a launch whose engine lacks the
    /// calls, or where Chromium never starts, behaves as with the switch off from its first window on. The engine is
    /// read first, so nothing latches the switch before Chromium reports (after Debug Settings has started).
    public var isActive: Bool { engine == .supported && isRequested }

    /// The browser read the engine's support once Chromium loaded. When that changes ``isActive`` (the engine has the
    /// calls, or turned out to lack them), the overlay hosts are told directly: their overlays move into the window or
    /// go back to their panels.
    public func engineResolved(_ resolved: Engine) {
        guard engine != resolved else { return }
        let was = isActive
        engine = resolved
        if isActive != was { WindowOverlayHost.inTreePagesActiveDidChange() }
    }

    /// `debug.cef` / `debug.layers` `in_tree`: `off`, `on`, `pending` (requested, the engine not loaded yet: nothing
    /// in-tree runs) or `unsupported_fork: <reason>`.
    public var status: String {
        guard isRequested else { return "off" }
        switch engine {
        case .unknown: return "pending"
        case .supported: return "on"
        case .unsupported(let reason): return "unsupported_fork: \(reason)"
        }
    }

    /// `debug.focus` `in_tree`: the mode, the page focus gate's moves, and the retired child-window guards, each of
    /// which must stay 0 with the mode on (``InTreeRetiredGuards``). Plain Foundation values.
    public var focusReport: [String: Any] {
        let gate = focus
        return [
            "status": status, "gate_allowed": gate.allowed, "gate_refused": gate.refused,
            "gate_last_refusal": gate.lastRefusal.map { $0 as Any } ?? NSNull(), "in_tree_guards": guards.counts,
        ]
    }

    #if DEBUG
    /// Tests set the mode directly (the latch keeps the first value otherwise). When that turns the mode off, a window
    /// whose overlays ``engineResolved(_:)`` moved onto it takes its panel again; no other window's overlays move.
    public func setForTesting(requested: Bool?, engine: Engine = .unknown) {
        let was = isActive
        latched = requested
        buildDefault = false
        source = "test"
        self.engine = engine
        if was, !isActive { WindowOverlayHost.returnRootsLeftInWindow() }
    }
    #endif
}

/// How often each path that in-tree pages retire still acted while the mode was on (`debug.focus` `in_tree_guards`).
/// Every count must stay 0: a nonzero one shows a page window or a cross-window path still exists in the mode.
@MainActor
public final class InTreeRetiredGuards {
    init() {}

    /// `ChildPageFocus` gave, took or reclaimed a page window's keys.
    public private(set) var childPageFocus = 0
    /// `CrossWindowInputGuard` would have dropped a key (bypassed in the mode: the key is delivered).
    public private(set) var crossWindowInput = 0
    /// `UnseenKeyboardGuard` refused a move to a page window's view.
    public private(set) var unseenKeyboardPageWindow = 0
    /// The overlay host took an event from a window below its panel (`takeEventFromBelow`).
    public private(set) var takeEventFromBelow = 0
    /// A divider catcher panel was made or moved.
    public private(set) var dividerCatchers = 0

    public enum Path: String, CaseIterable, Sendable {
        case childPageFocus = "child_page_focus", crossWindowInput = "cross_window_input"
        case unseenKeyboardPageWindow = "unseen_keyboard_page_window", takeEventFromBelow = "take_event_from_below"
        case dividerCatchers = "divider_catchers"
    }

    /// `path` acted; counted only while the mode is on.
    public func fired(_ path: Path) {
        guard InTreePages.shared.isActive else { return }
        switch path {
        case .childPageFocus: childPageFocus += 1
        case .crossWindowInput: crossWindowInput += 1
        case .unseenKeyboardPageWindow: unseenKeyboardPageWindow += 1
        case .takeEventFromBelow: takeEventFromBelow += 1
        case .dividerCatchers: dividerCatchers += 1
        }
    }

    /// Every count by its path's name.
    public var counts: [String: Int] {
        [Path.childPageFocus.rawValue: childPageFocus, Path.crossWindowInput.rawValue: crossWindowInput,
         Path.unseenKeyboardPageWindow.rawValue: unseenKeyboardPageWindow,
         Path.takeEventFromBelow.rawValue: takeEventFromBelow, Path.dividerCatchers.rawValue: dividerCatchers]
    }
}
