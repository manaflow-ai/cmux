#if os(iOS)
import QuartzCore
import SwiftUI
import UIKit

/// What one agent in a cursor is doing.
public enum CmuxCursorState: Hashable, Sendable {
    /// Working: a cmux Blue block that blinks on the shared clock.
    case working
    /// Waiting for you (a permission, a question): a solid attention block, still.
    case needsYou
    /// Finished, not looked at yet: a hollow block.
    case done
}

/// The Prompt brand's signature: a terminal's block cursor standing for a live agent. One agent is one
/// block; several agents in one workspace split it into panes, the way cmux splits a window
/// (2: side by side; 3: one tall, two stacked; 4: a 2 by 2 grid), each pane in its agent's state.
///
/// Drawn by Core Animation: the blink runs on the render server, every cursor in phase with the
/// wall clock (``CmuxBrand/Motion/blinkPeriod``, half the shared spinner period), so a screen of
/// working rows blinks as one, with no per-frame work in the app. Reduce Motion: no blink.
public struct CmuxCursorMark: View {
    public let panes: [CmuxCursorState]
    public let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameters:
    ///   - panes: one state per agent; more than four draw as four.
    ///   - height: the block's height; a single block is 0.58 of it wide, a split one 0.92.
    public init(_ panes: [CmuxCursorState], height: CGFloat) {
        self.panes = Array(panes.prefix(4))
        self.height = height
    }

    public init(_ state: CmuxCursorState, height: CGFloat) {
        self.init([state], height: height)
    }

    public static func width(panes: Int, height: CGFloat) -> CGFloat {
        (panes > 1 ? 0.92 : 0.58) * height
    }

    public var body: some View {
        CursorLayers(panes: panes, blinks: !reduceMotion)
            .frame(width: Self.width(panes: panes.count, height: height), height: height)
            .accessibilityHidden(true)
    }

    /// Each pane's rect in a `size` box with `gap` between panes.
    static func paneRects(count: Int, in size: CGSize, gap: CGFloat) -> [CGRect] {
        let w = size.width, h = size.height
        let half = (w - gap) / 2, halfH = (h - gap) / 2
        switch count {
        case ...1: return [CGRect(origin: .zero, size: size)]
        case 2: return [CGRect(x: 0, y: 0, width: half, height: h), CGRect(x: half + gap, y: 0, width: half, height: h)]
        case 3: return [CGRect(x: 0, y: 0, width: half, height: h),
                        CGRect(x: half + gap, y: 0, width: half, height: halfH),
                        CGRect(x: half + gap, y: halfH + gap, width: half, height: halfH)]
        default: return [CGRect(x: 0, y: 0, width: half, height: halfH), CGRect(x: half + gap, y: 0, width: half, height: halfH),
                         CGRect(x: 0, y: halfH + gap, width: half, height: halfH),
                         CGRect(x: half + gap, y: halfH + gap, width: half, height: halfH)]
        }
    }
}

private struct CursorLayers: UIViewRepresentable {
    let panes: [CmuxCursorState]
    let blinks: Bool

    func makeUIView(context: Context) -> CursorLayerView { CursorLayerView() }

    func updateUIView(_ view: CursorLayerView, context: Context) {
        view.configure(panes: panes, blinks: blinks)
    }
}

final class CursorLayerView: UIView {
    private var panes: [CmuxCursorState] = []
    private var blinks = true
    private var shapes: [CAShapeLayer] = []
    static let blinkKey = "cmux.cursor.blink"

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: CursorLayerView, _) in
            view.paint()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(panes: [CmuxCursorState], blinks: Bool) {
        guard panes != self.panes || blinks != self.blinks else { return }
        self.panes = panes
        self.blinks = blinks
        while shapes.count < max(1, panes.count) {
            let shape = CAShapeLayer()
            layer.addSublayer(shape)
            shapes.append(shape)
        }
        while shapes.count > max(1, panes.count) { shapes.removeLast().removeFromSuperlayer() }
        setNeedsLayout()
        paint()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        guard h > 0 else { return }
        let gap = max(1, (h * 0.1).rounded())
        let rects = CmuxCursorMark.paneRects(count: panes.count, in: bounds.size, gap: panes.count > 1 ? gap : 0)
        let radius = max(1, h * CmuxBrand.Radius.cursorFraction)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, shape) in shapes.enumerated() where index < rects.count {
            let state = index < panes.count ? panes[index] : .working
            // A hollow block's stroke sits inside its rect, so outlined and filled panes are one size.
            let line = state == .done ? max(1, h * 0.09) : 0
            let rect = rects[index].insetBy(dx: line / 2, dy: line / 2)
            shape.frame = bounds
            shape.path = UIBezierPath(roundedRect: rect, cornerRadius: max(0.5, min(radius, rect.width / 2) - line / 2)).cgPath
            shape.lineWidth = line
        }
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // A layer that leaves the window loses its animations; put the blink back on the clock.
        paint()
    }

    private func paint() {
        let traits = traitCollection
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, shape) in shapes.enumerated() {
            let state = index < panes.count ? panes[index] : .working
            switch state {
            case .working:
                shape.fillColor = CmuxBrand.Palette.signal.uiColor.resolvedColor(with: traits).cgColor
                shape.strokeColor = nil
            case .needsYou:
                shape.fillColor = CmuxBrand.Palette.attention.uiColor.resolvedColor(with: traits).cgColor
                shape.strokeColor = nil
            case .done:
                shape.fillColor = UIColor.clear.cgColor
                shape.strokeColor = CmuxBrand.Palette.done.uiColor.resolvedColor(with: traits).cgColor
            }
            if state == .working, blinks, window != nil {
                addBlink(to: shape)
            } else {
                shape.removeAnimation(forKey: Self.blinkKey)
                shape.opacity = 1
            }
        }
        CATransaction.commit()
        setNeedsLayout()
    }

    private func addBlink(to shape: CAShapeLayer) {
        guard shape.animation(forKey: Self.blinkKey) == nil else { return }
        let period = CmuxBrand.Motion.blinkPeriod
        let blink = CAKeyframeAnimation(keyPath: "opacity")
        let floor = CmuxBrand.Motion.blinkFloor
        // On for about half, a short eased fall, off, a short rise: a terminal's blink, softened.
        blink.values = [1, 1, floor, floor, 1]
        blink.keyTimes = [0, 0.42, 0.52, 0.92, 1]
        blink.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 4)
        blink.duration = period
        blink.repeatCount = .infinity
        blink.isRemovedOnCompletion = false
        // Every cursor at the same phase at the same moment: the phase is the wall clock mod the period.
        let now = CACurrentMediaTime()
        let into = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: period)
        blink.beginTime = shape.convertTime(now - into, from: nil)
        blink.fillMode = .both
        shape.add(blink, forKey: Self.blinkKey)
    }
}

/// The cmux chevron, the app icon's glyph (design/agent-icons/svg/cmux.svg): a terminal prompt.
/// Where it appears, you can type to an agent. Fills its rect, keeping its 88:126 shape.
public struct CmuxPromptChevron: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        // The glyph's own box: x 19...107, y 0...126.
        let glyph = CGSize(width: 88, height: 126)
        let scale = min(rect.width / glyph.width, rect.height / glyph.height)
        let ox = rect.midX - glyph.width * scale / 2, oy = rect.midY - glyph.height * scale / 2
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + (x - 19) * scale, y: oy + y * scale) }
        var path = Path()
        path.move(to: p(19, 0))
        path.addLine(to: p(107, 63))
        path.addLine(to: p(19, 126))
        path.addLine(to: p(19, 86))
        path.addLine(to: p(67, 63))
        path.addLine(to: p(19, 40))
        path.closeSubpath()
        return path
    }
}

/// The cmux mark: the chevron in the icon's gradient, the block cursor after it. The only place the
/// gradient may appear inside the app (Settings' footer, empty states, the launch).
public struct CmuxPromptMark: View {
    let height: CGFloat
    let state: CmuxCursorState?

    public init(height: CGFloat, cursor state: CmuxCursorState? = .working) {
        self.height = height
        self.state = state
    }

    public var body: some View {
        HStack(alignment: .center, spacing: height * 0.22) {
            CmuxPromptChevron()
                .fill(LinearGradient(colors: CmuxBrand.Palette.iconGradient.map { Color(hex: $0) },
                                     startPoint: .leading, endPoint: .trailing))
                .frame(width: height * 88 / 126, height: height)
            if let state { CmuxCursorMark(state, height: height) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("cmux")
    }
}
#endif
