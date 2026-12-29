#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// The dots of a terminal's loading mark: a prompt and its cursor (`>_`) on a small dot matrix.
///
/// A terminal with nothing of its own to show (never drawn on this phone, and the Mac's screen
/// not read yet) showed a made-up prompt on its grid card ("zsh — zsh", "$" and a block) and
/// grey bars on its page (Aziz, 2026-12-17: the card "shows an incorrect terminal briefly").
/// Both are this mark now, at the same place on the card and on the page, so the card that
/// grows into the page lands on itself. It never lies over rows or over a frame kept of the
/// page: a terminal that has either shows that (design/placeholder-inventory.md).
public enum TerminalLoadingGlyph {
    /// A dot of the matrix.
    public struct Cell: Hashable, Sendable {
        public let column: Int
        public let row: Int

        public init(_ column: Int, _ row: Int) {
            self.column = column
            self.row = row
        }
    }

    public static let columns = 9
    public static let rows = 5
    /// A dot's diameter and the distance between two dots' centres (points on the page).
    public static let dot: CGFloat = 6
    public static let pitch: CGFloat = 9

    /// The prompt's chevron, two dots thick.
    public static let prompt: [Cell] = [
        Cell(0, 0), Cell(1, 0), Cell(1, 1), Cell(2, 1), Cell(2, 2), Cell(3, 2), Cell(1, 3), Cell(2, 3), Cell(0, 4), Cell(1, 4),
    ]
    /// The cursor after it, on the bottom row.
    public static let cursor: [Cell] = [Cell(5, 4), Cell(6, 4), Cell(7, 4), Cell(8, 4)]
    /// The matrix's other dots, drawn faint.
    public static let unlit: [Cell] = {
        let lit = Set(prompt + cursor)
        return (0 ..< rows).flatMap { row in (0 ..< columns).map { Cell($0, row) } }.filter { !lit.contains($0) }
    }()

    public static var size: CGSize {
        CGSize(width: CGFloat(columns - 1) * pitch + dot, height: CGFloat(rows - 1) * pitch + dot)
    }

    /// `cells` as circles in the mark's own bounds.
    public static func path(_ cells: [Cell]) -> CGPath {
        let path = CGMutablePath()
        for cell in cells {
            path.addEllipse(in: CGRect(x: CGFloat(cell.column) * pitch, y: CGFloat(cell.row) * pitch, width: dot, height: dot))
        }
        return path
    }

    /// The mark's centre on a page `width` x `height`: the middle of the page between its top bar
    /// (`topInset`) and its bottom chrome (`bottomInset`, 0 for a view that already ends there),
    /// between the side insets, as the reference app sits its mark (Aziz, 2026-12-19: "ours
    /// should sit in the center"; it sat in the middle of the card's share of the page, high on
    /// the page). Kept inside what the grid card shows (`width x cardAspect` points from the
    /// page's top) so the card never cuts it. The card and the page ask with the same numbers,
    /// so the mark does not move as the card grows into the page.
    public static func center(width: CGFloat, height: CGFloat, topInset: CGFloat, bottomInset: CGFloat = 0,
                              leading: CGFloat, trailing: CGFloat, cardAspect: CGFloat) -> CGPoint {
        let band = max(0, width - leading - trailing)
        let bottom = max(topInset, height - bottomInset)
        let middle = topInset + (bottom - topInset) / 2
        // Its lowest place on the card: its bottom edge a margin above the card's.
        let shown = band * cardAspect - size.height / 2 - 12
        return CGPoint(x: leading + band / 2, y: max(topInset, min(middle, shown)))
    }

    /// The lit dots at rest and the matrix behind them (opacity of the terminal's text colour).
    public static let rest: Double = 0.6
    public static let faint: Double = 0.12
    /// One glint across the prompt, then a rest, and the cursor's pulse (seconds).
    public static let glint: Double = 1.1
    public static let period: Double = 1.8
    public static let pulse: Double = 0.9
}

/// A terminal's loading mark (``TerminalLoadingGlyph``) in the terminal's text colour.
///
/// At rest it is two filled shapes, so a grid card's picture draws it (`cmuxMobileDrawsStill`).
/// On a page that is waiting for its Mac (`animates`) a glint crosses the prompt and the cursor
/// pulses: two Core Animation loops on the render server, no work per frame on the main thread.
/// Reduce Motion and a still show the mark at rest.
public struct TerminalLoadingMark: View {
    let color: UIColor
    /// The page waits for its terminal: the mark moves and says so.
    var animates = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cmuxMobileDrawsStill) private var still
    private static let holdsStill = ProcessInfo.processInfo.arguments.contains("-cmux-stills")

    public init(color: UIColor, animates: Bool = false) {
        self.color = color
        self.animates = animates
    }

    public var body: some View {
        let tint = Color(uiColor: color)
        let size = TerminalLoadingGlyph.size
        ZStack {
            Path(TerminalLoadingGlyph.path(TerminalLoadingGlyph.unlit)).fill(tint.opacity(TerminalLoadingGlyph.faint))
            Path(TerminalLoadingGlyph.path(TerminalLoadingGlyph.prompt + TerminalLoadingGlyph.cursor)).fill(tint.opacity(TerminalLoadingGlyph.rest))
            if animates, !reduceMotion, !still, !Self.holdsStill {
                TerminalLoadingGlow(color: color)
            }
        }
        .frame(width: size.width, height: size.height)
        // The line under the mark takes no room: the dots stay where the card drew them.
        .overlay(alignment: .top) {
            if animates {
                // placeholder-ok: a terminal never drawn on this phone, whose Mac has not answered, has no frame or rows to stand in
                Text("Loading…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(tint.opacity(0.42))
                    .fixedSize()
                    .offset(y: size.height + 12)
            }
        }
        .accessibilityElement(children: .ignore)
        // placeholder-ok: the same wait, said to VoiceOver; nothing cached can stand in
        .accessibilityLabel(Text("Loading terminal"))
        .accessibilityHidden(!animates)
    }
}

/// The mark where the page's grid card shows it (``TerminalLoadingGlyph/center(width:height:topInset:bottomInset:leading:trailing:cardAspect:)``).
struct TerminalLoadingMarkPlaced: View {
    let color: UIColor
    let topInset: CGFloat
    /// The page's bottom chrome inside this view (a grid card is the whole page; the page's own
    /// cover ends where that chrome begins: 0).
    var bottomInset: CGFloat = 0
    let leading: CGFloat
    let trailing: CGFloat
    let cardAspect: CGFloat
    var animates = false

    var body: some View {
        GeometryReader { proxy in
            TerminalLoadingMark(color: color, animates: animates)
                .position(TerminalLoadingGlyph.center(width: proxy.size.width, height: proxy.size.height, topInset: topInset,
                                                      bottomInset: bottomInset, leading: leading, trailing: trailing,
                                                      cardAspect: cardAspect))
        }
        .allowsHitTesting(false)
    }
}

/// The moving part of the mark: the prompt's dots at full strength seen through a band that
/// crosses them, and the cursor's dots pulsing. Mounted only while the mark moves.
private struct TerminalLoadingGlow: UIViewRepresentable {
    let color: UIColor

    func makeUIView(context: Context) -> TerminalLoadingGlowView { TerminalLoadingGlowView() }

    func updateUIView(_ view: TerminalLoadingGlowView, context: Context) { view.tint(color) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TerminalLoadingGlowView, context: Context) -> CGSize? {
        TerminalLoadingGlyph.size
    }
}

final class TerminalLoadingGlowView: UIView {
    private let prompt = CAShapeLayer()
    private let band = CAGradientLayer()
    private let cursor = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        // The mark's own bounds, so the band that masks the prompt has a rect to be placed in.
        let bounds = CGRect(origin: .zero, size: TerminalLoadingGlyph.size)
        prompt.frame = bounds
        cursor.frame = bounds
        prompt.path = TerminalLoadingGlyph.path(TerminalLoadingGlyph.prompt)
        cursor.path = TerminalLoadingGlyph.path(TerminalLoadingGlyph.cursor)
        cursor.opacity = 0
        band.colors = [UIColor.clear.cgColor, UIColor.white.cgColor, UIColor.clear.cgColor]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.anchorPoint = .zero
        prompt.mask = band
        layer.addSublayer(prompt)
        layer.addSublayer(cursor)
        // The system drops layer animations while the app is in the background, and those added
        // before the app is active at launch: the loops start again when it comes forward.
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(restart), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func tint(_ color: UIColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        prompt.fillColor = color.cgColor
        cursor.fillColor = color.cgColor
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            start()
        } else {
            band.removeAnimation(forKey: "glint")
            cursor.removeAnimation(forKey: "pulse")
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A loop that was dropped (the view left a window and came back in one pass) starts again.
        if band.animation(forKey: "glint") == nil || cursor.animation(forKey: "pulse") == nil { start() }
    }

    @objc private func restart() { start() }

    private func start() {
        guard window != nil else { return }
        let size = TerminalLoadingGlyph.size
        let width = size.width * 0.7
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.bounds = CGRect(x: 0, y: 0, width: width, height: size.height)
        band.position = CGPoint(x: -width, y: 0)
        CATransaction.commit()
        // Every mark in step (the card's held copy and the page's own): the phase from the clock.
        let now = Date().timeIntervalSinceReferenceDate
        // motion: allow the mark's own loop; Reduce Motion and a still never mount this view (TerminalLoadingMark).
        let cross = CABasicAnimation(keyPath: "position.x")
        cross.fromValue = -width
        cross.toValue = size.width
        cross.duration = TerminalLoadingGlyph.glint
        cross.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // motion: allow the same loop: one glint, then a rest until the period ends.
        let glint = CAAnimationGroup()
        glint.animations = [cross]
        glint.duration = TerminalLoadingGlyph.period
        glint.repeatCount = .infinity
        glint.isRemovedOnCompletion = false
        glint.timeOffset = now.truncatingRemainder(dividingBy: TerminalLoadingGlyph.period)
        band.add(glint, forKey: "glint")
        // motion: allow the cursor's pulse, part of the same loop under the same gate.
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0
        pulse.toValue = 1
        pulse.duration = TerminalLoadingGlyph.pulse
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.timeOffset = now.truncatingRemainder(dividingBy: TerminalLoadingGlyph.pulse * 2)
        cursor.add(pulse, forKey: "pulse")
    }
}
#endif
