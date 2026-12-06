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
