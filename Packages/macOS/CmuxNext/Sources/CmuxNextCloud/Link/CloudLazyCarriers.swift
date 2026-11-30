import Foundation

/// Listed Cloud machines start their carrier serve on first use, not at the list read (`CMUX_CLOUD_LAZY_CARRIERS=1`;
/// default off until real-machine tested). Off, every listed live machine connects at once, as before.
public struct CloudLazyCarriers {
    public init() {}
    public static var enabled: Bool { ProcessInfo.processInfo.environment["CMUX_CLOUD_LAZY_CARRIERS"] == "1" }
}

/// A listed machine nothing has used yet, under ``CloudLazyCarriers``: no serve and no dial until a connect or an
/// attach (opening a workspace or terminal, a click, a start's or move's wait); a record's running edge leaves it idle.
@MainActor public final class CloudFirstUse {
    public var waiting = false
    public nonisolated init() {}
}
