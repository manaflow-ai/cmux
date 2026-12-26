public import AppKit
public import CmuxNextDesign

extension BackdropSwitchClock {
    /// A window's shown background (``ColorTransition/presentedBackdrop(of:)``, its `picture` and
    /// fade) with ``nextChange`` as `next_change`, ISO-8601 UTC ("" when it does not switch).
    public func backdropReport(of window: NSWindow?) -> JSONValue {
        var backdrop = window.map(ColorTransition.presentedBackdrop) ?? [:]
        backdrop["next_change"] = nextChange.map { $0.ISO8601Format() } ?? ""
        return .object(backdrop.mapValues(JSONValue.string))
    }

    /// `themes.backdrop`: per window its number, whether it is key and ``backdropReport(of:)``.
    /// Release builds serve it too (`debug.themes` is DEV only), so `cmux wallpaper show` reports
    /// the picture a NIGHTLY shows.
    public func backdropsReport(of windows: [NSWindow?]) -> JSONValue {
        .object(["windows": .array(windows.map { window in
            .object(["window_number": .number(Double(window?.windowNumber ?? 0)),
                     "key": .bool(window?.isKeyWindow == true), "backdrop": backdropReport(of: window)])
        })])
    }
}
