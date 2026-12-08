import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// Type for the native onboarding panels (the helper drag panel): system font.
enum OnboardingMetrics {
    /// The type scale's steps, so every panel follows Interface Size.
    static var bodyFont: NSFont { Typography.system(size: TypeScale.body) }
}

extension OnboardingModel.Step {
    /// The tool window's fixed content size: one calm size, a smaller one for Computer Use and a taller
    /// one for Make cmux Yours (cmux#49636: five densities, two rows of backgrounds, Opacity and Material;
    /// 720 since the Where chats run row, cmux#51876: at 620 Opacity and Material sat over Skip and Continue, and
    /// the intro walk probe, webviews/scripts/intro-walk.mjs, walks at this size and checks the footer is clickable).
    var windowSize: NSSize {
        switch self {
        case .computerUse: NSSize(width: 520, height: 480)
        case .makeItYours: NSSize(width: 640, height: 720)
        default: NSSize(width: 640, height: 520)
        }
    }
}

/// Label factory: non-editable, theme colors, wraps when `lines` is not 1.
enum OnboardingLabel {
    static func make(_ text: String = "", font: NSFont = OnboardingMetrics.bodyFont, color: NSColor = Palette.textPrimary, lines: Int = 1) -> ChromeLabel {
        let label = lines == 1 ? ChromeLabel(labelWithString: text) : ChromeLabel(wrappingLabelWithString: text)
        label.font = font
        label.textColor = color
        label.maximumNumberOfLines = lines
        label.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if lines != 1 {
            // Below NSWindow's stay-put priority (500): a long translation
            // wraps or clips inside the fixed window instead of growing it.
            label.setContentCompressionResistancePriority(.init(490), for: .vertical)
        }
        return label
    }
}

/// Re-runs `render` whenever an observable property it read changes;
/// changes in one main-actor turn coalesce into one render.
@MainActor
final class RenderLoop {
    private let render: () -> Void
    private var active = true
    /// The armed registration, cancelled with the loop (a cancelled loop left it in every registrar it read).
    private var registration: CancellableTracking.Held?

    init(_ render: @escaping () -> Void) {
        self.render = render
        arm()
    }

    func cancel() {
        active = false
        registration = nil // its end cancels it
    }

    private func arm() {
        guard active else { return }
        registration = nil
        registration = CancellableTracking.track(render) { [weak self] in
            Task { @MainActor in self?.arm() }
        }.registration.held
    }
}
