#if os(iOS)
import CmuxMobileDesign
import CmuxScreenKitUI
public import UIKit

/// The app is portrait in the `phone` layout everywhere but a Mac's screen, which turns with the
/// phone (or as its options menu locks it). In the `wide` layout (regular width and height:
/// iPhone Duo's inner display) it turns everywhere, as an iPad's does: people hold it either
/// way. ``CmuxMobileLayoutClass`` decides which, from size classes only. The app delegate
/// returns ``allowed(in:)`` from `application(_:supportedInterfaceOrientationsFor:)`.
@MainActor
public final class ScreenSharingOrientation {
    public static let shared = ScreenSharingOrientation()

    /// Whether a Mac's screen is on screen.
    public private(set) var isPresenting = false

    /// The screen's own choice (`ScreenOrientation.shared`) while a Mac's screen
    /// shows, else the window's resting orientations.
    public func allowed(in window: UIWindow?) -> UIInterfaceOrientationMask {
        isPresenting ? ScreenOrientation.shared.allowed : Self.resting(Self.layout(of: window))
    }

    /// The window's layout class, or its scene's when the system asks with no window.
    private static func layout(of window: UIWindow?) -> CmuxMobileLayoutClass {
        if let window { return CmuxMobileLayoutClass(window.traitCollection) }
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        return scene.map { CmuxMobileLayoutClass($0.traitCollection) } ?? .phone
    }

    /// Portrait in the `phone` layout; any orientation but upside down (as the Info.plist
    /// lists) in the `wide` one.
    nonisolated static func resting(_ layout: CmuxMobileLayoutClass) -> UIInterfaceOrientationMask {
        layout == .wide ? .allButUpsideDown : .portrait
    }

    /// The window's layout class changed (a fold or an unfold): a fold turns the app back to
    /// portrait, an unfold lets it turn.
    public func layoutChanged() {
        update()
    }

    /// The screen appeared: the phone may turn.
    func begin() {
        isPresenting = true
        update()
    }

    /// The screen went away: back to the window's resting orientations.
    func end() {
        guard isPresenting else { return }
        isPresenting = false
        // A lock chosen in this session's menu ends with it.
        ScreenOrientation.shared.lock(.auto)
        update()
    }

    private func update() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                var controller = window.rootViewController
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                while let presented = controller?.presentedViewController {
                    presented.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = presented
                }
            }
            if !isPresenting, Self.resting(CmuxMobileLayoutClass(scene.traitCollection)) == .portrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait), errorHandler: Self.ignoreGeometryError)
            }
        }
    }

    /// What a refused portrait request does: nothing (the next `update()` asks again). UIKit calls
    /// it on a background queue, so it is not main-actor isolated: as an inline closure in this
    /// `@MainActor` class it inherited the isolation and trapped there (EXC_BREAKPOINT in
    /// `dispatch_assert_queue`, AllUIStatesChatFeedCaptureUITests testFeed, step aed9d983).
    nonisolated static let ignoreGeometryError: @Sendable (any Error) -> Void = { _ in }
}
#endif
