public import CmuxNextSettings
public import Observation

/// Weak holder for a `PageWebView` wired into Settings' presentation closures before the view is claimed.
@MainActor
public final class WeakSettingsPageBox {
    public weak var page: PageWebView?

    public init() {}
}

/// Observable revision bumped when Settings enters or leaves Full Window presentation so
/// `SettingsHostSection` re-emits `full_window` immediately.
@MainActor
@Observable
public final class SettingsPresentationSignal {
    public var revision = 0

    public init() {}
}

/// Handles `cmux.settings.close` from the Settings React page (Back/Close buttons and Escape in Full Window mode).
@MainActor
public final class SettingsFullWindowClosePart: PageProvider {
    public static let op = "cmux.settings.close"
    private let close: @MainActor () -> Bool

    public init(close: @escaping @MainActor () -> Bool) {
        self.close = close
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.op else { throw PageError.unknownOp(op) }
        return ["closed": .bool(close())]
    }
}
