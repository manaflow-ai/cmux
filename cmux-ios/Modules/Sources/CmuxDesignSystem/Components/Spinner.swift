import SwiftUI
import UIKit

/// The app's one spinner: a thin arc (72% of the circle, round caps) that turns clockwise once
/// per `Motion.spinnerPeriod`.
///
/// The turn is a Core Animation rotation the render server runs: no per-frame work in the app,
/// however many spinners a list shows. Its phase is the clock's time mod the period, so every
/// spinner on screen sits at the same angle at the same moment. Under Reduce Motion the arc
/// holds still.
public struct Spinner: View {
    /// Share of the circle the arc covers.
    public nonisolated static let arcLength: CGFloat = 0.72

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let size: CGFloat
    let tint: ColorToken

    /// A spinner `size` points on a side.
    public init(size: CGFloat = 20, tint: ColorToken = Palette.label2) {
        self.size = size
        self.tint = tint
    }

    /// A spinner at a control size: mini 10, small 14, regular 20, large 28 pt.
    public init(_ controlSize: ControlSize, tint: ColorToken = Palette.label2) {
        self.init(size: Self.side(for: controlSize), tint: tint)
    }

    /// The side a control size gives.
    public nonisolated static func side(for controlSize: ControlSize) -> CGFloat {
        switch controlSize {
        case .mini: 10
        case .small: 14
        case .large, .extraLarge: 28
        default: 20
        }
    }

    /// The stroke width at a side: 1.5 pt up to 12 pt, thicker as it grows.
    public nonisolated static func lineWidth(side: CGFloat) -> CGFloat { max(1.5, side / 8) }

    public var body: some View {
        Host(tint: tint, reduceMotion: reduceMotion)
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel("Loading")
            .accessibilityAddTraits(.updatesFrequently)
    }

    private struct Host: UIViewRepresentable {
        let tint: ColorToken
        let reduceMotion: Bool

        func makeUIView(context: Context) -> SpinnerArcView { SpinnerArcView() }

        func updateUIView(_ view: SpinnerArcView, context: Context) {
            // Resolved from the SwiftUI environment, so a subtree forced into the other
            // appearance draws that appearance's ink.
            let ink = tint.value(
                dark: context.environment.colorScheme == .dark,
                highContrast: context.environment.colorSchemeContrast == .increased
            )
            view.ink = ink.uiColor.cgColor
            view.holdsStill = reduceMotion
        }
    }
}

/// The spinner's drawing: one shape layer with a repeating rotation.
final class SpinnerArcView: UIView {
    private static let turnKey = "cmux.spinner.turn"
    /// Wall-clock time minus media time, read once: the media clock stops while the device
    /// sleeps and the wall clock does not, so one offset keeps every spinner in one phase.
    private static let epoch = Date().timeIntervalSince1970 - CACurrentMediaTime()

    private let arc = CAShapeLayer()

    var ink: CGColor? {
        didSet { arc.strokeColor = ink }
    }

    var holdsStill = false {
        didSet { if holdsStill != oldValue { turn() } }
    }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        arc.fillColor = nil
        arc.lineCap = .round
        arc.strokeStart = 0
        arc.strokeEnd = Spinner.arcLength
        layer.addSublayer(arc)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        let line = Spinner.lineWidth(side: side)
        // No implicit animation of the path or frame when the host resizes.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        arc.lineWidth = line
        arc.path = CGPath(ellipseIn: arc.bounds.insetBy(dx: line / 2, dy: line / 2), transform: nil)
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        turn()
    }

    /// Starts the turn when the view is on screen and motion is allowed; stops it otherwise.
    private func turn() {
        arc.removeAnimation(forKey: Self.turnKey)
        guard window != nil, !holdsStill else { return }
        let period = Motion.spinnerPeriod
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * CGFloat.pi
        spin.duration = period
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        let now = CACurrentMediaTime()
        let into = (now + Self.epoch).truncatingRemainder(dividingBy: period)
        spin.beginTime = arc.convertTime(now - into, from: nil)
        arc.add(spin, forKey: Self.turnKey)
    }
}
