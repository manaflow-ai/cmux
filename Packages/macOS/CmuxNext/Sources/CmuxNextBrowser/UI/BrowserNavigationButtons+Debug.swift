#if DEBUG
public import AppKit
import CmuxNextDesign

/// What `debug.browser.toolbar` reads of Back, Forward and Reload (captures and live checks of Chrome's toolbar
/// rules): each button's place in the window (top-left points, as `debug.mouse` takes them), whether it is enabled,
/// its tooltip and label, the rows its menu would show now, and Reload's mode.
extension BrowserNavigationButtons {
    private func button(_ name: String) -> ChromeIconButton? {
        switch name {
        case "back": chrome?.backButton
        case "forward": chrome?.forwardButton
        case "reload": chrome?.reloadButton
        default: nil
        }
    }

    /// The center of the button named `back`, `forward` or `reload` in its window, from the top-left; nil for
    /// another name or a button with no window.
    public func debugCenter(_ name: String) -> CGPoint? {
        guard let button = button(name), let window = button.window else { return nil }
        let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        return CGPoint(x: center.x, y: (window.contentView?.bounds.height ?? window.frame.height) - center.y)
    }

    /// `<button>_enabled|tooltip|label|menu|center`, `reload_mode`, `devtools` and `url`. A menu is the titles of the
    /// rows it would show (separators as `-`), joined by `|`; empty when the button has none now.
    public var debugReport: [String: String] {
        var fields: [String: String] = [
            "reload_mode": reloadMode.visible == .stop ? "stop" : "reload",
            "devtools": isDevToolsAttached ? "1" : "0",
            "url": tab?.state.url?.absoluteString ?? "",
        ]
        for name in ["back", "forward", "reload"] {
            guard let button = button(name) else { continue }
            fields["\(name)_enabled"] = button.isEnabled ? "1" : "0"
            fields["\(name)_tooltip"] = button.themedToolTip ?? ""
            fields["\(name)_label"] = button.accessibilityLabel() ?? ""
            let rows = button.menuProvider?()?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
            fields["\(name)_menu"] = rows.joined(separator: "|")
            if let center = debugCenter(name) { fields["\(name)_center"] = "\(Int(center.x)),\(Int(center.y))" }
            // The drawn shape and inks: side, corner radius, fill (model value, sRGB hex + alpha) and icon tint.
            fields["\(name)_side"] = "\(Int(button.bounds.width))x\(Int(button.bounds.height))"
            fields["\(name)_radius"] = String(format: "%.1f", button.layer?.cornerRadius ?? 0)
            fields["\(name)_fill"] = Self.hex(button.layer?.backgroundColor)
            fields["\(name)_tint"] = Self.hex(button.contentTintColor?.cgColor)
        }
        if let line = chrome?.chromeSeparatorLayer, line.superlayer != nil {
            fields["separator"] = "\(Self.hex(line.backgroundColor)) h\(line.frame.height)"
        } else {
            fields["separator"] = "none"
        }
        fields["toolbar_fill"] = Self.hex(chrome?.toolbar.layer?.backgroundColor)
        return fields
    }

    /// `#RRGGBB@alpha` in sRGB, or `none`.
    private static func hex(_ color: CGColor?) -> String {
        guard let color, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let srgb = color.converted(to: space, intent: .defaultIntent, options: nil),
              let c = srgb.components, c.count >= 3 else { return "none" }
        let byte = { (v: CGFloat) in Int((v * 255).rounded()) }
        return String(format: "#%02X%02X%02X@%.2f", byte(c[0]), byte(c[1]), byte(c[2]), srgb.alpha)
    }
}
#endif
