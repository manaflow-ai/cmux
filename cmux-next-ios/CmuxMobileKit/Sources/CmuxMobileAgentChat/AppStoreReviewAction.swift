#if os(iOS)
// Isolated in its own file without importing `CmuxMobileModel` so `StoreKit`'s
// `AppStore` symbol never collides with `CmuxMobileModel.AppStore`.
import StoreKit
import SwiftUI
import UIKit

/// Invokes Apple's native in-app App Store rating sheet (`@Environment(\.requestReview)`).
///
/// In DEBUG builds, tests can install `AppStoreReviewBridge.debugHandler` to observe and
/// verify review requests deterministically without blocking on a simulator system dialog.
@MainActor
public enum AppStoreReviewBridge {
    #if DEBUG
    /// Optional DEBUG/UITest interceptor. Return `true` to handle the request without calling
    /// StoreKit, or `false` to fall through to StoreKit.
    public static var debugHandler: (@MainActor () -> Bool)?
    #endif

    /// Requests the system App Store rating dialog using SwiftUI's `RequestReviewAction`.
    static func request(using action: RequestReviewAction) {
        #if DEBUG
        if let handler = debugHandler, handler() {
            return
        }
        // In automated gallery/UI test runs, skip invoking StoreKit's real XPC dialog so the
        // test harness stays deterministic while still testing the full card state transition.
        if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-mock-review-prompt") {
            return
        }
        #endif
        action()
    }
}
#endif
