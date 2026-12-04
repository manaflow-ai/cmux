#if DEBUG && os(iOS)
import UIKit

/// `-cmux-mobile-animation-speed SPEED` (DEBUG, UI tests only): every animation in the app's
/// windows runs at SPEED (0.1 is ten times slower), as the Simulator's Slow Animations does, so a
/// UI test can act inside a push or a pop that a finger can reach and XCTest cannot
/// (ChiefTabBarDuringPushUITests). It sets each window layer's `speed` once the scene is up and
/// changes nothing else.
@MainActor
enum SlowAnimationsDebug {
    static let flag = "-cmux-mobile-animation-speed"

    static func applyIfRequested() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count,
              let speed = Float(arguments[index + 1]), speed > 0 else { return }
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows { window.layer.speed = speed }
        }
    }
}
#endif
