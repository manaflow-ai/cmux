#if os(iOS)
import CmuxMobileDesign
import UIKit

/// The root's hand-off from one screen to the next (`RootView.handOff()`): the screen being left, as
/// the window still shows it, laid over the next one and faded out with `spring`.
///
/// Setup and the shell host UIKit controllers (setup's navigation stack, the tabs' hosting
/// controller), whose content arrives and leaves in the frame SwiftUI inserts or removes them. An
/// animated swap (the crossfade the root had) faded nothing: Welcome went in one frame and setup
/// faded in from the bare background, and on sign-out the shell went the same way (T48,
/// `SignInHandoffUITests`). A snapshot of the window as the render server still shows it
/// (`afterScreenUpdates: false`, taken in the update that swaps the screens, before it is drawn)
/// fades out over the next screen, which is already in place, settled.
///
/// `hidingSheet`: the sheet the window presents (the email sheet whose code just signed in, under
/// Reduce Motion) goes at once, under the snapshot. SwiftUI slides a sheet down even in a transaction
/// that disables animations, and that slide under the fading snapshot drew the sheet twice (T48).
/// Its container stays hidden for the rest of the dismissal, which removes it.
///
/// The fade is one moving part of the change (`ScreenHandoff`): work waiting for the change runs once it ends.
@MainActor
enum LeavingScreenFade {
    static func run(_ spring: CmuxMobileSpring, hidingSheet: Bool = false) {
        // The app's own window: not the keyboard's, nor the app lock's above it.
        let windows = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .filter { $0.windowLevel == .normal && !$0.isHidden }
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first,
              let snapshot = window.snapshotView(afterScreenUpdates: false) else { return }
        snapshot.frame = window.bounds
        snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        window.addSubview(snapshot)
        if hidingSheet {
            window.rootViewController?.presentedViewController?.presentationController?.containerView?.isHidden = true
        }
        let motion = ScreenHandoff.started()
        let fade = spring.animator()
        fade.addAnimations { snapshot.alpha = 0 }
        fade.addCompletion { _ in
            snapshot.removeFromSuperview()
            motion.finished()
        }
        fade.startAnimation()
    }
}
#endif
