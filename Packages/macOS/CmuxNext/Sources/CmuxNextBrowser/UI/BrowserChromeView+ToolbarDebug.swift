#if DEBUG
public import AppKit
import CmuxNextDesign

/// What `debug.browser.toolbar` reads of Back, Forward and Reload (captures and live checks of Chrome's toolbar
/// rules): each button's place in the window (top-left points, as `debug.mouse` takes them), whether it is enabled,
/// its tooltip and label, the rows its menu would show now, and Reload's mode.
extension BrowserChromeView {
    /// The button named `back`, `forward` or `reload`.
    private func debugToolbarButton(_ name: String) -> ChromeIconButton? {
        switch name {
        case "back": backButton
        case "forward": forwardButton
        case "reload": reloadButton
        default: nil
        }
    }

    /// The center of the button named `name` in its window, from the top-left; nil for another name or a button
    /// with no window.
    public func debugToolbarButtonCenter(_ name: String) -> CGPoint? {
        guard let button = debugToolbarButton(name), let window = button.window else { return nil }
        let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        return CGPoint(x: center.x, y: (window.contentView?.bounds.height ?? window.frame.height) - center.y)
    }

    /// `<button>_enabled|tooltip|label|menu|center`, `reload_mode`, `devtools` and `url`. A menu is the titles of the
    /// rows it would show (separators as `-`), joined by `|`; empty when the button has none now.
    public var debugToolbarReport: [String: String] {
        var fields: [String: String] = [
            "reload_mode": reloadMode.visible == .stop ? "stop" : "reload",
            "devtools": isDevToolsAttached ? "1" : "0",
            "url": tab.state.url?.absoluteString ?? "",
        ]
        for name in ["back", "forward", "reload"] {
            guard let button = debugToolbarButton(name) else { continue }
            fields["\(name)_enabled"] = button.isEnabled ? "1" : "0"
            fields["\(name)_tooltip"] = button.themedToolTip ?? ""
            fields["\(name)_label"] = button.accessibilityLabel() ?? ""
            let rows = button.menuProvider?()?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
            fields["\(name)_menu"] = rows.joined(separator: "|")
            if let center = debugToolbarButtonCenter(name) { fields["\(name)_center"] = "\(Int(center.x)),\(Int(center.y))" }
        }
        return fields
    }
}
#endif
