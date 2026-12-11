import Foundation

/// Whether a switch that is read once a launch has `value`. A DEBUG launch can also force the
/// at-rest fixes on by name for that launch alone (`CMUX_MOBILE_REST_FIX=scope,cover,clock`, or
/// `all`; the rest bench's arms), which stores nothing.
public enum RestFix {
    public static func on(_ item: DevSwitch, _ value: String, forced name: String,
                          defaults: UserDefaults = .standard) -> Bool {
        #if DEBUG
        if forced.contains(name) || forced.contains("all") { return true }
        #endif
        return defaults.string(forKey: item.key) == value
    }

    #if DEBUG
    static let forced: Set<String> = Set((ProcessInfo.processInfo.environment["CMUX_MOBILE_REST_FIX"] ?? "")
        .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    #endif
}
