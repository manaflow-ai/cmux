#if os(iOS)
import CmuxMobileDesign
import UIKit

/// Sign-out's hand-off to Welcome: the signed-in screen as it was last drawn, laid over Welcome and
/// faded out with `spring`.
///
/// The shell and setup host UIKit controllers (the tabs' hosting controller, setup's navigation
/// stack), which leave the screen in the frame SwiftUI removes them. An animated removal faded
/// nothing: the screen went to the bare background in one frame and Welcome faded in from it (T48,
/// the sign-out reads of `SignInHandoffUITests`). A snapshot of the window as the render server
/// still shows it (`afterScreenUpdates: false`, taken in the update that removes the screen, before
/// that update is drawn) fades out over Welcome instead, which arrives already in place.
@MainActor
enum LeavingScreenFade {
    static func run(_ spring: CmuxMobileSpring) {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow),
              let snapshot = window.snapshotView(afterScreenUpdates: false) else { return }
        snapshot.frame = window.bounds
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        window.addSubview(snapshot)
        let fade = spring.animator()
        fade.addAnimations { snapshot.alpha = 0 }
        fade.addCompletion { _ in snapshot.removeFromSuperview() }
        fade.startAnimation()
    }
}
#endif
