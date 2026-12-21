#if os(iOS)
import CmuxMobileDesign
import CmuxScreenKitUI
public import UIKit

/// The app is portrait in the `phone` layout on iPhone, except while a Mac's screen is shown. A
/// native iPad can be compact in multitasking and still turns in every orientation. The `wide`
/// layout (regular width and height: iPhone Duo's inner display) also turns everywhere. The app
/// delegate returns ``allowed(in:)`` from `application(_:supportedInterfaceOrientationsFor:)`.
@MainActor
public final class ScreenSharingOrientation {
    public static let shared = ScreenSharingOrientation()

    /// Whether a Mac's screen is on screen.
    public private(set) var isPresenting = false

    /// The screen's own choice (`ScreenOrientation.shared`) while a Mac's screen
    /// shows, else the window's resting orientations.
    public func allowed(in window: UIWindow?) -> UIInterfaceOrientationMask {
        if isPresenting { return ScreenOrientation.shared.allowed }
        let traits = window?.traitCollection ?? UIApplication.shared.connectedScenes
            .lazy.compactMap { ($0 as? UIWindowScene)?.traitCollection }.first
        // UIKit may ask before a scene exists. An iPad can launch in any orientation.
        return Self.resting(traits.map { CmuxMobileLayoutClass($0) } ?? .phone,
                            idiom: traits?.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom)
    }

    nonisolated static func resting(_ layout: CmuxMobileLayoutClass, idiom: UIUserInterfaceIdiom) -> UIInterfaceOrientationMask {
        if idiom == .pad { return .all }
        return layout == .wide ? .allButUpsideDown : .portrait
    }

    /// The window's layout or idiom changed. A fold on iPhone Duo may return to the phone layout,
    /// while a native iPad keeps its rotation freedom through compact multitasking windows.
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
            if !isPresenting,
               Self.resting(CmuxMobileLayoutClass(scene.traitCollection), idiom: scene.traitCollection.userInterfaceIdiom) == .portrait {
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
