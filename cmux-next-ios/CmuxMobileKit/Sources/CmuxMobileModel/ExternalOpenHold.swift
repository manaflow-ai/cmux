#if DEBUG
import Foundation
import Observation

/// `-cmux-hold-external-opens`: a link the app would hand to Safari (or another app) is held and
/// recorded here instead. UI tests that judge a tap by what it opened (AppReviewGateUITests'
/// dead-control walk, AccountDeletionAppStoreUITests' Manage Subscription) read the record from
/// the app's `debug.external-opens` probe: Safari crashes on the slim simulators the gate runs on,
/// and its crash failed those tests on PRs that touched neither (#67616, #63553, #38805). Every
/// open path checks `hold(_:)` first: SwiftUI's `openURL` (the app root's action) and
/// `UIApplication.shared.open` callers (Manage Subscription's fallback).
@MainActor
@Observable
public final class ExternalOpenHold {
    public nonisolated static let isRequested = ProcessInfo.processInfo.arguments.contains("-cmux-hold-external-opens")
    public static let shared = ExternalOpenHold()

    public private(set) var opened: [String] = []

    /// True when the open was held (recorded, not handed off).
    public func hold(_ url: URL) -> Bool {
        guard Self.isRequested else { return false }
        opened.append(url.absoluteString)
        return true
    }
}
#endif
