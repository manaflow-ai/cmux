import CmuxNextCompat
import CmuxNextDesign
public import CoreGraphics
import GhosttyNextKit

/// The terminal's padding inside its pane's content border
/// (`window-padding-x`, `window-padding-y`, `window-padding-balance`).
///
/// Two layers compose in order:
/// 1. `cmuxDefault` (`PaneChromeMetrics.terminalTextInset`, 4 pt, no balance) loads before the
///    user's Ghostty files so user `window-padding-*` values win verbatim in square panes.
/// 2. `Metrics.terminalChromePaddingFloor` (`0` in square panes such as `flat`, card corner radius
///    in rounded styles such as `shell` and `connected-tab-sheet`) applies per edge after user
///    files (`max(userEdge, floor)`), preventing corner clipping without double-padding users who
///    already configure larger padding.
public nonisolated struct TerminalPadding: Equatable, Sendable {
    public var leading: CGFloat
    public var trailing: CGFloat
    public var top: CGFloat
    public var bottom: CGFloat
    /// Ghostty centers the grid in the leftover space.
    public var balanced: Bool

    /// Ghostty's defaults (2 pt on every side, no balance).
    public static let ghosttyDefault = TerminalPadding(leading: 2, trailing: 2, top: 2, bottom: 2, balanced: false)

    /// cmux's fixed Ghostty config default: `PaneChromeMetrics.terminalTextInset` (4 pt) on every
    /// side, no balance, so the grid's leftover goes to the right and bottom.
    public static let cmuxDefault = TerminalPadding(
        leading: PaneChromeMetrics.terminalTextInset,
        trailing: PaneChromeMetrics.terminalTextInset,
        top: PaneChromeMetrics.terminalTextInset,
        bottom: PaneChromeMetrics.terminalTextInset,
        balanced: false
    )

    /// Config lines for `cmuxDefault`, loaded before the user's files.
    static var cmuxDefaultConfigLines: [String] {
        let inset = Int(PaneChromeMetrics.terminalTextInset)
        return ["window-padding-x = \(inset)", "window-padding-y = \(inset)", "window-padding-balance = false"]
    }

    /// Raises any edge below `floor` so a rounded chrome card never clips terminal cells, while
    /// keeping larger user padding and `balanced` untouched.
    public func clamped(minimumFloor floor: CGFloat) -> TerminalPadding {
        let minimum = max(0, floor)
        guard minimum > 0 else { return self }
        return TerminalPadding(
            leading: max(leading, minimum),
            trailing: max(trailing, minimum),
            top: max(top, minimum),
            bottom: max(bottom, minimum),
            balanced: balanced
        )
    }

    /// Ghostty override lines needed to lift `self` to at least `floor` on every edge; empty when
    /// `floor <= 0` or every edge already clears it.
    func chromeFloorOverrideLines(minimumFloor floor: CGFloat) -> [String] {
        let clamped = self.clamped(minimumFloor: floor)
        guard clamped != self else { return [] }
        var lines: [String] = []
        if clamped.leading != leading || clamped.trailing != trailing {
            lines.append("window-padding-x = \(Int(clamped.leading.rounded())),\(Int(clamped.trailing.rounded()))")
        }
        if clamped.top != top || clamped.bottom != bottom {
            lines.append("window-padding-y = \(Int(clamped.top.rounded())),\(Int(clamped.bottom.rounded()))")
        }
        return lines
    }
}

extension GhosttyRuntime {
    /// The padding in the config the surfaces use now.
    public var terminalPadding: TerminalPadding {
        guard let config else { return TerminalPadding.cmuxDefault.clamped(minimumFloor: Metrics.terminalChromePaddingFloor) }
        return Self.terminalPadding(of: config)
    }

    static func terminalPadding(of config: ghostty_config_t) -> TerminalPadding {
        var padding = TerminalPadding.ghosttyDefault
        // ghostty_config_window_padding_s (manaflow-ai/ghostty#251).
        var x = ghostty_config_window_padding_s()
        if configGet(config, &x, key: "window-padding-x") {
            padding.leading = CGFloat(x.top_left)
            padding.trailing = CGFloat(x.bottom_right)
        }
        var y = ghostty_config_window_padding_s()
        if configGet(config, &y, key: "window-padding-y") {
            padding.top = CGFloat(y.top_left)
            padding.bottom = CGFloat(y.bottom_right)
        }
        var balance: UnsafePointer<CChar>?
        if configGet(config, &balance, key: "window-padding-balance"), let balance {
            padding.balanced = String(cString: balance) != "false"
        }
        return padding
    }

    /// Loads cmux's fixed padding default into `config`; call before the user's
    /// files so their `window-padding-*` lines win.
    static func loadPaddingDefault(into config: ghostty_config_t) {
        for line in TerminalPadding.cmuxDefaultConfigLines {
            line.withCString { ghostty_config_load_string(config, $0, UInt(line.utf8.count), "cmux-next") }
        }
    }

    /// Enforces `floor` per edge after user Ghostty files load, lifting only edges that would clip
    /// against a rounded card's corners while preserving larger user padding and balance.
    static func applyChromePaddingFloor(to config: ghostty_config_t,
                                        floor: CGFloat = Metrics.terminalChromePaddingFloor) {
        let resolved = terminalPadding(of: config)
        for line in resolved.chromeFloorOverrideLines(minimumFloor: floor) {
            line.withCString { ghostty_config_load_string(config, $0, UInt(line.utf8.count), "cmux-next") }
        }
    }

    /// Reloads Ghostty's config whenever the active window chrome's corner-clearance floor changes.
    func installPaddingObserver() {
        // task-owner: process-wide singleton (`GhosttyRuntime.shared`), lives for the process lifetime.
        paddingObservation = Task { [weak self] in
            for await floor in ObservationStream({ Int(Metrics.terminalChromePaddingFloor) }) {
                guard let self, self.loadedChromePaddingFloor != floor else { continue }
                self.reloadConfig()
            }
        }
    }

    /// The padding a user config made of `text` (Ghostty config lines)
    /// resolves to, loaded the way `loadConfig` loads it, for tests.
    static func terminalPadding(configText text: String) -> TerminalPadding? {
        guard let config = ghostty_config_new() else { return nil }
        defer { ghostty_config_free(config) }
        loadPaddingDefault(into: config)
        text.withCString { ghostty_config_load_string(config, $0, UInt(text.utf8.count), "test") }
        applyChromePaddingFloor(to: config)
        ghostty_config_finalize(config)
        return terminalPadding(of: config)
    }
}
