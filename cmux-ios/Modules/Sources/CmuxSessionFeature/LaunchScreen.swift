import CmuxDesignSystem
import SwiftUI

/// The first frame after launch, while the saved session is read: the launch screen's mark,
/// re-drawn so the hand-off from the launch screen shows no change. The same image, the same
/// 72 pt chevron, the same center, on `bg`. Never a spinner.
public struct LaunchScreen: View {
    private let intro: WelcomeIntroClock

    public init() {
        intro = .process
    }

    init(intro: WelcomeIntroClock) {
        self.intro = intro
    }

    public var body: some View {
        // Full screen, so the mark centers on the screen as iOS centers the launch image, not in
        // the safe area.
        CmuxLogoMark(chevronHeight: Self.markHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.bg)
            .ignoresSafeArea()
            .onDisappear { intro.launchFrameDidLeave() }
    }

    /// The solid chevron's height on the launch screen.
    static let markHeight: CGFloat = 72
}

/// The cmux chevron: the chevron layer of the app icon, the image the launch screen shows
/// (`LaunchMark` in the app's asset catalog), glow included. The image is `imageHeight` points
/// tall with its solid chevron `imageChevronHeight` tall at its center; `chevronHeight` scales it
/// so the solid chevron is that tall.
struct CmuxLogoMark: View {
    var chevronHeight: CGFloat

    private static let imageName = "LaunchMark"
    private static let imageHeight: CGFloat = 86
    private static let imageChevronHeight: CGFloat = 72
    /// The app's asset catalog (main bundle) has the image: the launch screen reads the same
    /// entry. A host without it (a preview) gets the chevron drawn from the same measurements.
    private static let hasImage = UIImage(named: imageName, in: .main, with: nil) != nil

    var body: some View {
        if Self.hasImage {
            Image(Self.imageName, bundle: .main)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(height: Self.imageHeight * chevronHeight / Self.imageChevronHeight)
                .accessibilityHidden(true)
        } else {
            let width = chevronHeight * BrandMark.aspect
            BrandMark.path(at: .zero, height: chevronHeight)
                .fill(LinearGradient(stops: BrandMark.ramp, startPoint: .leading, endPoint: .trailing))
                .frame(width: width, height: chevronHeight)
                .accessibilityHidden(true)
        }
    }
}
