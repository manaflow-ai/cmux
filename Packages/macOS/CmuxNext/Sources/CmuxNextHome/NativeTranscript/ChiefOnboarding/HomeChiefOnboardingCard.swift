import AppKit
import CmuxHomeRender
import CmuxNextDesign
import CmuxNextHomeModel
import SwiftUI

/// Meet Chief inline onboarding surface (`ChiefOnboarding`): hosts the SwiftUI macOS 26 Liquid Glass
/// opening messages, transparent auto-pick status line, compact model trigger pill, and 3-column
/// Liquid Glass model picker inside `HomeNativeTranscriptView`.
final class HomeChiefOnboardingCard: NSView {
    /// Horizontal offset reserved to align cleanly with incoming transcript bubbles.
    static let tailReach: CGFloat = 5
    static let rise: CGFloat = 6

    let model = HomeChiefOnboardingViewModel()
    private let hostingController: NSHostingController<HomeChiefOnboardingView>

    var state: HomeChiefOnboardingState? { model.state }
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    var onReturnFocusToComposer: () -> Void = {} {
        didSet { model.onReturnFocusToComposer = onReturnFocusToComposer }
    }
    private(set) var scale: CGFloat = 1

    override init(frame: NSRect) {
        hostingController = NSHostingController(rootView: HomeChiefOnboardingView(model: model))
        super.init(frame: frame)
        hostingController.sizingOptions = []
        let hosted = hostingController.view
        hosted.translatesAutoresizingMaskIntoConstraints = true
        addSubview(hosted)

        model.onAction = { [weak self] action in self?.onAction(action) }
        model.onLayoutChanged = { [weak self] in
            guard let self else { return }
            self.invalidateIntrinsicContentSize()
            self.needsLayout = true
            self.superview?.needsLayout = true
            self.superview?.superview?.needsLayout = true
        }

        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeChiefOnboardingStrings.accessibilityTitle)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `state` and re-measures if anything visible changed.
    func apply(_ state: HomeChiefOnboardingState) {
        guard state != model.state else { return }
        model.apply(state)
    }

    /// Updates only the queued prompt preview without disturbing expanded picker state.
    func setQueuedPrompt(_ prompt: String?) {
        guard var current = model.state, current.queuedPrompt != prompt else { return }
        current.queuedPrompt = prompt
        model.apply(current)
    }

    /// Forgets what it showed when dismissed; the next ``apply(_:)`` starts fresh.
    func clear() {
        model.state = nil
        model.isExpanded = false
        model.searchQuery = ""
    }

    /// Applies the active chat palette colors to the SwiftUI onboarding theme.
    func applyColors(bubbles: HomePalette, primary _: NSColor, secondary _: NSColor, tertiary _: NSColor,
                     fill _: NSColor, hover _: NSColor, selection _: NSColor, inset _: NSColor,
                     border _: NSColor, lit _: NSColor, danger: NSColor) {
        model.applyTheme(bubbles: bubbles, danger: danger)
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        model.scale = scale
        invalidateIntrinsicContentSize()
        needsLayout = true
        superview?.needsLayout = true
        superview?.superview?.needsLayout = true
    }

    // MARK: Keyboard

    override func cancelOperation(_ sender: Any?) {
        guard !isHidden, let state else { return }
        if model.isExpanded {
            model.collapsePicker(returnFocus: true)
        } else if state.reopened {
            onAction(.dismiss)
            onReturnFocusToComposer()
        }
    }

    // MARK: Motion & Layout

    func animateIn() {
        wantsLayer = true
        guard let layer else { return }
        Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: 2 * Self.rise * scale)
        Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
    }

    func height(for width: CGFloat) -> CGFloat {
        let clampedWidth = max(260, width)
        let size = hostingController.sizeThatFits(in: CGSize(width: clampedWidth, height: 2400))
        return ceil(max(120, size.height))
    }

    override func layout() {
        super.layout()
        if hostingController.view.frame != bounds {
            hostingController.view.frame = bounds
        }
    }
}
