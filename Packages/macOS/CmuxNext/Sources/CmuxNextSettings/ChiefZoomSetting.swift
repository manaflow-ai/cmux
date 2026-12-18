import Foundation

/// The Chief transcript's display zoom. It is separate from the zoom used by
/// ACP agent chat panes so each surface can be sized independently.
public struct ChiefZoomSetting: Sendable {
    public init() {}
    public static let configPath = ["home", "chiefZoom"]
    public static let fallback = 1.0
    public static let range: ClosedRange<Double> = 0.5...2.0
    public static let step = 0.1

    public static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Double {
        guard let value = root.value(at: configPath) else { return fallback }
        guard let number = value.doubleValue, number.isFinite else {
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "home.chiefZoom",
                                                  message: "expected a number from 0.5 to 2.0"))
            return fallback
        }
        if !range.contains(number) {
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "home.chiefZoom",
                                                  message: "expected a zoom from 0.5 to 2.0; clamped"))
        }
        return min(max(number, range.lowerBound), range.upperBound)
    }
}
