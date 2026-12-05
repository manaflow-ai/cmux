public import CmuxNextDesign
import CoreGraphics

/// Parses the pane chrome keys under `layout` in cmux.json through Rust (`layout.pane_chrome`,
/// cmux-tui/crates/cmux-config/src/app_ops/layout/chrome.rs, with its tests): `panePadding`,
/// `paneCornerRadius`, `cornerPadding`, `paneSeparation`, `paneBorder`, `paneBorderColor` and
/// `paneBorderWidth`, their ranges and diagnostics. A bad value is skipped with a diagnostic and
/// falls back to the default.
enum PaneChromeConfigParser {
    static func parse(_ root: JSONValue) -> (overrides: PaneChromeOverrides, diagnostics: [SettingsDiagnostic]) {
        let reply = SettingsRust.answer("layout.pane_chrome", ["root": root.keeping([["layout"]])])
        let diagnostics = (reply["diagnostics"]?.arrayValue ?? []).compactMap(SettingsDiagnostic.init(layout:))
        let members = reply["overrides"]
        let points = { (key: String) in members?[key]?.doubleValue.map { CGFloat($0) } }
        let borderColor = members?["borderColor"].flatMap { color -> ThemeRGB? in
            guard let red = color["red"]?.doubleValue, let green = color["green"]?.doubleValue,
                  let blue = color["blue"]?.doubleValue, let alpha = color["alpha"]?.doubleValue else { return nil }
            return ThemeRGB(red: red, green: green, blue: blue, alpha: alpha)
        }
        let overrides = PaneChromeOverrides(
            padding: points("padding"), cornerRadius: points("cornerRadius"), cornerPadding: points("cornerPadding"),
            border: members?["border"]?.stringValue.flatMap(PaneBorderStyle.init(rawValue:)), borderColor: borderColor,
            borderWidth: points("borderWidth"),
            separation: members?["separation"]?.stringValue.flatMap(PaneSeparation.init(rawValue:))
        )
        return (overrides, diagnostics)
    }

    /// "#RRGGBB" or "#RRGGBBAA" (the leading # optional).
    static func color(hex text: String) -> ThemeRGB? {
        let digits = text.hasPrefix("#") ? String(text.dropFirst()) : text
        guard digits.count == 6 || digits.count == 8, let value = UInt32(digits, radix: 16) else { return nil }
        guard digits.count == 8 else { return ThemeRGB(hex: value) }
        return ThemeRGB(hex: value >> 8, alpha: Double(value & 0xFF) / 255)
    }
}
