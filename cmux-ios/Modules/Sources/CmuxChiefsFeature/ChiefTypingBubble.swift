import CmuxDesignSystem
import SwiftUI
import UIKit

/// The three-dot typing bubble Messages shows: over a pinned tile's avatar, and in a row in place
/// of the preview while the Chief types or runs.
///
/// The dots pulse with a Core Animation animation on the render server: no per-frame body while a
/// Chief types.
struct ChiefTypingBubble: View {
    var body: some View {
        ChiefTypingDots()
            .frame(width: ChiefTypingDotsView.width, height: ChiefTypingDotsView.dot)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Palette.surfaceRaised, in: .capsule)
            .accessibilityLabel("Typing")
    }
}

private struct ChiefTypingDots: UIViewRepresentable {
    func makeUIView(context: Context) -> ChiefTypingDotsView { ChiefTypingDotsView() }
    func updateUIView(_ view: ChiefTypingDotsView, context: Context) {}
}

/// Three 7 pt dots 4 pt apart in `label2`; dot i's opacity is
/// 0.35 + 0.65 * max(0, sin(4t - 0.8i)), every bubble in step (the phase comes from the clock).
final class ChiefTypingDotsView: UIView {
    static let dot: CGFloat = 7
    static let spacing: CGFloat = 4
    static let width = dot * 3 + spacing * 2
    /// One period of sin(4t).
    private static let period = Double.pi / 2
    private let dots = (0..<3).map { _ in CALayer() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        for (index, dot) in dots.enumerated() {
            dot.frame = CGRect(x: CGFloat(index) * (Self.dot + Self.spacing), y: 0, width: Self.dot, height: Self.dot)
            dot.cornerRadius = Self.dot / 2
            layer.addSublayer(dot)
        }
        recolor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ChiefTypingDotsView, _: UITraitCollection) in
            view.recolor()
        }
        // The system drops layer animations while the app is in the background.
        NotificationCenter.default.addObserver(
            self, selector: #selector(restartPulse), name: UIApplication.willEnterForegroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(restartPulse), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize { CGSize(width: Self.width, height: Self.dot) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startPulse() }
    }

    private func recolor() {
        let color = Palette.label2.uiColor.resolvedColor(with: traitCollection).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for dot in dots { dot.backgroundColor = color }
        CATransaction.commit()
    }

    @objc private func restartPulse() { startPulse() }

    private func startPulse() {
        // Reduce Motion: three still dots (the typing state stays readable without motion).
        if UIAccessibility.isReduceMotionEnabled {
            for dot in dots {
                dot.removeAnimation(forKey: "pulse")
                dot.opacity = 0.6
            }
            return
        }
        let samples = 24
        let values = (0...samples).map { step -> Double in
            0.35 + 0.65 * max(0, sin(Double(step) / Double(samples) * 2 * .pi))
        }
        let keyTimes = (0...samples).map { NSNumber(value: Double($0) / Double(samples)) }
        let phase = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period)
        for (index, dot) in dots.enumerated() {
            dot.opacity = 0.35
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            pulse.values = values
            pulse.keyTimes = keyTimes
            pulse.duration = Self.period
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            // sin(4t - 0.8i) is sin(4(t - 0.2i)): dot i runs 0.2 s behind.
            var offset = (phase - 0.2 * Double(index)).truncatingRemainder(dividingBy: Self.period)
            if offset < 0 { offset += Self.period }
            pulse.timeOffset = offset
            dot.add(pulse, forKey: "pulse")
        }
    }
}
