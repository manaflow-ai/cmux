#if os(iOS)
import SwiftUI
import Symbols
import UIKit

/// A copy button's feedback: its glyph morphs to a checkmark (the SF Symbol replace transition),
/// holds, then morphs back, with a light tap. With Reduce Motion the glyphs crossfade instead.
/// `IconAction`'s SwiftUI buttons get the same through `contentTransition` (`IconActionLabel`).
@MainActor
public enum CopyMorph {
    /// How long the checkmark holds before the copy glyph comes back.
    public static let hold: Duration = .seconds(1.5)
    /// The crossfade under Reduce Motion.
    static let crossfade: TimeInterval = 0.2

    /// Shows `image` in `view`: a symbol replace, or a crossfade under Reduce Motion.
    public static func show(_ image: UIImage?, in view: UIImageView) {
        guard let image, view.image != nil, view.window != nil else {
            view.image = image
            return
        }
        if UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: view, duration: crossfade, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                view.image = image
            }
        } else {
            view.setSymbolImage(image, contentTransition: .replace)
        }
    }

    /// The light tap a copy plays (when the app's haptics are on).
    public static func tap() {
        guard CmuxMobileTheme.standard.haptics.isEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
    }

    /// Copied: `view` morphs to a checkmark and back to `original` after `hold`, with the tap and
    /// a "Copied" announcement, then `done` runs. Returns the task that morphs it back (cancel it
    /// when the view is reused: it then neither morphs back nor calls `done`).
    @discardableResult
    public static func copied(_ view: UIImageView, restoring original: UIImage?, then done: (@MainActor () -> Void)? = nil) -> Task<Void, Never> {
        let checkmark = UIImage(systemName: "checkmark", withConfiguration: original?.symbolConfiguration ?? view.image?.symbolConfiguration)
        show(checkmark, in: view)
        tap()
        UIAccessibility.post(notification: .announcement, argument: "Copied")
        return Task { @MainActor [weak view] in
            try? await Task.sleep(for: hold)
            guard !Task.isCancelled, let view else { return }
            show(original, in: view)
            done?()
        }
    }
}

public extension Animation {
    /// This animation, or a short crossfade under Reduce Motion (a glyph swap that still shows
    /// it changed, with no movement), where `unlessReduceMotion` would drop it.
    @MainActor var crossfadeUnderReduceMotion: Animation {
        UIAccessibility.isReduceMotionEnabled ? .easeInOut(duration: CopyMorph.crossfade) : self
    }
}

public extension View {
    /// A symbol's change morphs (replace), or crossfades under Reduce Motion.
    func copyMorphTransition() -> some View { modifier(CopyMorphTransition()) }
}

private struct CopyMorphTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content.contentTransition(.opacity)
        } else {
            content.contentTransition(.symbolEffect(.replace))
        }
    }
}
#endif
