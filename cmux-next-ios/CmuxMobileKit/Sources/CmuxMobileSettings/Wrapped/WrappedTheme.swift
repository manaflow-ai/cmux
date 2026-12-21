#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// Wrapped's copy, from this module's string catalog.
func wl(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }

/// Flat, loud color: every card has its own ground, an ink that reads on it, and a pop color for the
/// one thing the card is about. The story looks the same in light and dark mode, like a printed poster:
/// a near-black ground with colored shapes made every card look alike at night.
struct WrappedPalette: Equatable {
    /// The card's ground.
    var base: Color
    /// The big shapes behind the type.
    var shape: Color
    /// A second, quieter shape color.
    var shapeAlt: Color
    var ink: Color
    var secondaryInk: Color
    /// The number, the #1, the sticker.
    var accent: Color
    /// Text drawn on `accent` (a sticker's words).
    var onAccent: Color

    static func of(_ card: WrappedCard) -> WrappedPalette {
        let look = card.look
        return WrappedPalette(
            base: look.ground, shape: look.pop,
            shapeAlt: look.groundInk.opacity(0.1),
            ink: look.groundInk, secondaryInk: look.groundInk.opacity(0.74),
            accent: look.pop, onAccent: look.popInk)
    }
}

/// The few colors everything is drawn from.
enum WrappedInk {
    static let night = Color(wrappedHex: 0x0E0D12)
    static let paper = Color(wrappedHex: 0xFFF6E8)
    static let blue = Color(wrappedHex: 0x2F45FF)
    static let lime = Color(wrappedHex: 0xD4FF3F)
    static let pink = Color(wrappedHex: 0xFF5AA8)
    static let orange = Color(wrappedHex: 0xFF6B1A)
    static let violet = Color(wrappedHex: 0x7B3BFF)
    static let mint = Color(wrappedHex: 0x3EF0B0)
    static let sun = Color(wrappedHex: 0xFFC629)
}

/// One card's look: its ground, the ink on it, and its pop color with the ink on that.
struct WrappedLook {
    var ground: Color
    var groundInk: Color
    var pop: Color
    var popInk: Color
}

extension WrappedCard {
    /// Neighbours never share a ground.
    var look: WrappedLook {
        let n = WrappedInk.night, p = WrappedInk.paper
        switch self {
        case .intro: return WrappedLook(ground: WrappedInk.blue, groundInk: p, pop: WrappedInk.lime, popInk: n)
        case .fresh: return WrappedLook(ground: WrappedInk.lime, groundInk: n, pop: WrappedInk.violet, popInk: p)
        case .agents: return WrappedLook(ground: WrappedInk.lime, groundInk: n, pop: WrappedInk.blue, popInk: p)
        case .turns: return WrappedLook(ground: WrappedInk.pink, groundInk: n, pop: WrappedInk.sun, popInk: n)
        case .rhythm: return WrappedLook(ground: p, groundInk: n, pop: WrappedInk.orange, popInk: n)
        case .busiestDay: return WrappedLook(ground: WrappedInk.orange, groundInk: n, pop: p, popInk: n)
        case .streak: return WrappedLook(ground: WrappedInk.violet, groundInk: p, pop: WrappedInk.lime, popInk: n)
        case .clock: return WrappedLook(ground: WrappedInk.mint, groundInk: n, pop: WrappedInk.pink, popInk: n)
        case .projects: return WrappedLook(ground: WrappedInk.sun, groundInk: n, pop: WrappedInk.blue, popInk: p)
        case .harnesses: return WrappedLook(ground: WrappedInk.blue, groundInk: p, pop: WrappedInk.pink, popInk: n)
        case .models: return WrappedLook(ground: WrappedInk.pink, groundInk: n, pop: WrappedInk.lime, popInk: n)
        case .pullRequests: return WrappedLook(ground: WrappedInk.violet, groundInk: p, pop: WrappedInk.sun, popInk: n)
        case .firstChat: return WrappedLook(ground: p, groundInk: n, pop: WrappedInk.blue, popInk: p)
        case .setup: return WrappedLook(ground: WrappedInk.orange, groundInk: n, pop: p, popInk: n)
        case .summary: return WrappedLook(ground: n, groundInk: p, pop: WrappedInk.lime, popInk: n)
        }
    }

    /// Which arrangement of shapes sits behind the card.
    var motif: WrappedMotif {
        switch self {
        case .intro: return .orbit
        case .summary: return .plain
        case .fresh, .pullRequests: return .stairs
        case .agents, .harnesses: return .bigDisc
        case .turns, .models: return .stripes
        case .rhythm, .setup: return .corner
        case .busiestDay, .projects: return .halfDisc
        case .streak, .firstChat: return .pills
        case .clock: return .ring
        }
    }
}

extension Color {
    init(wrappedHex hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

enum WrappedMotif { case plain, orbit, stairs, bigDisc, stripes, corner, halfDisc, pills, ring }

/// The card's ground: one flat color and a few big solid shapes that swing in when the card shows and
/// then drift slowly (still with Reduce Motion).
struct WrappedBackground: View {
    let palette: WrappedPalette
    var motif: WrappedMotif = .orbit
    let animated: Bool
    @State private var arrived = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                palette.base
                // At accessibility text sizes the words fill the screen: the ground stays, the shapes go.
                if typeSize.isAccessibilitySize {
                    EmptyView()
                } else if animated && !reduceMotion {
                    TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                        shapes(size: proxy.size, t: context.date.timeIntervalSinceReferenceDate)
                    }
                } else {
                    shapes(size: proxy.size, t: 0)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            if animated && !reduceMotion {
                withAnimation(.spring(duration: 0.9, bounce: 0.28)) { arrived = true }
            } else {
                arrived = true
            }
        }
    }

    /// Every shape stays in the top half, clear of the close button where it can: a card's words sit at the bottom, and never under a shape.
    /// The shapes sit in their own ZStack: handed to a TimelineView as siblings, they were stacked like a
    /// VStack, each in its own slice of the screen, and `.position` then put the lower ones on the words.
    private func shapes(size: CGSize, t: Double) -> some View {
        ZStack { motifShapes(size: size, t: t) }
            .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func motifShapes(size: CGSize, t: Double) -> some View {
        let w = size.width, h = size.height
        let drift = CGFloat(sin(t * 0.4)) * 10
        let turn = Angle.degrees(sin(t * 0.25) * 4)
        let away: CGFloat = arrived ? 0 : 1
        switch motif {
        case .plain:
            EmptyView()
        case .orbit:
            Circle().fill(palette.shape)
                .frame(width: w * 1.05, height: w * 1.05)
                .position(x: w * 0.95 + away * w, y: h * 0.1 + drift)
            Circle().fill(palette.shapeAlt)
                .frame(width: w * 0.3, height: w * 0.3)
                .position(x: w * 0.12 - away * w, y: h * 0.3 - drift)
        case .stairs:
            ForEach(0..<4, id: \.self) { step in
                RoundedRectangle(cornerRadius: 24, style: .continuous).fill(step.isMultiple(of: 2) ? palette.shape : palette.shapeAlt)
                    .frame(width: w * (0.3 + 0.14 * CGFloat(step)), height: h * 0.06)
                    .position(x: w - w * (0.15 + 0.07 * CGFloat(step)) + 24 + away * w, y: h * (0.19 + 0.07 * CGFloat(step)) + drift * 0.3)
            }
        case .bigDisc:
            Circle().fill(palette.shape)
                .frame(width: w * 1.1, height: w * 1.1)
                .position(x: w * 0.2, y: -w * 0.12 - away * w + drift)
        case .stripes:
            ForEach(0..<4, id: \.self) { band in
                Capsule().fill(band.isMultiple(of: 2) ? palette.shape : palette.shapeAlt)
                    .frame(width: w * 1.5, height: h * 0.045)
                    .rotationEffect(.degrees(-22) + turn)
                    .position(x: w * 0.8 + away * w * 1.4, y: h * (0.02 + 0.075 * CGFloat(band)) + drift)
            }
        case .corner:
            RoundedRectangle(cornerRadius: 60, style: .continuous).fill(palette.shape)
                .frame(width: w * 0.9, height: w * 0.9)
                .rotationEffect(.degrees(18) + turn)
                .position(x: w * 1.05 + away * w, y: h * 0.06 + drift)
        case .halfDisc:
            Circle().fill(palette.shape)
                .frame(width: w * 1.3, height: w * 1.3)
                .position(x: w * 0.5, y: -w * 0.28 - away * w + drift)
        case .pills:
            ForEach(0..<3, id: \.self) { pill in
                Capsule().fill(pill == 1 ? palette.shapeAlt : palette.shape)
                    .frame(width: w * 0.2, height: h * (0.24 + 0.05 * CGFloat(pill)))
                    .rotationEffect(.degrees(28) + turn)
                    .position(x: w * (0.52 + 0.19 * CGFloat(pill)), y: h * (0.08 + 0.03 * CGFloat(pill)) - away * h * 0.5 + drift)
            }
        case .ring:
            Circle().strokeBorder(palette.shape, lineWidth: w * 0.14)
                .frame(width: w * 0.95, height: w * 0.95)
                .rotationEffect(turn)
                .position(x: w * 0.98 + away * w, y: h * 0.08 + drift)
        }
    }
}

/// A line of the card's sentence: big, heavy, wide. At accessibility sizes it keeps the standard width,
/// so a long word ("requests.") still fits a line instead of breaking off its last letters.
struct WrappedLine: View {
    let text: String
    let palette: WrappedPalette
    var size: Font.TextStyle = .largeTitle
    var color: Color?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Text(text)
            .font(.system(size).weight(.black).width(typeSize.isAccessibilitySize ? .standard : .expanded))
            .foregroundStyle(color ?? palette.ink)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The small line under a card's sentence.
struct WrappedAside: View {
    let text: String
    let palette: WrappedPalette

    var body: some View {
        Text(text)
            .font(.title3.weight(.semibold))
            .foregroundStyle(palette.secondaryInk)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A tilted solid block in the pop color: the persona, a quote, the one fact a card points at.
struct WrappedSticker<Content: View>: View {
    let palette: WrappedPalette
    var tilt: Double = -4
    @ViewBuilder let content: Content
    @State private var landed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .foregroundStyle(palette.onAccent)
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .background(palette.accent, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .rotationEffect(.degrees(landed ? tilt : tilt - 14))
            .scaleEffect(landed ? 1 : 1.35)
            .opacity(landed ? 1 : 0)
            .onAppear {
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.55, bounce: 0.45).delay(0.55)) { landed = true }
            }
    }
}

/// A giant number that counts up from zero once its card shows and lands with a small overshoot (at
/// once with Reduce Motion).
struct WrappedCounter: View {
    let value: Int
    let palette: WrappedPalette
    var size: CGFloat = 168
    var color: Color?
    @State private var shown = 0
    @State private var landed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(shown, format: .number)
            .contentTransition(.numericText(value: Double(shown)))
            .font(.system(size: size, weight: .black).width(.compressed))
            .monospacedDigit()
            .foregroundStyle(color ?? palette.accent)
            .lineLimit(1)
            .minimumScaleFactor(0.3)
            .scaleEffect(landed || reduceMotion ? 1 : 0.6, anchor: .bottomLeading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(value, format: .number))
            .onAppear {
                guard shown != value else { return }
                if reduceMotion {
                    shown = value
                    landed = true
                } else {
                    withAnimation(.spring(duration: 0.6, bounce: 0.5).delay(0.2)) { landed = true }
                    withAnimation(.snappy(duration: 1.3).delay(0.25)) { shown = value }
                }
            }
    }
}

/// Lifts its content in, `index` steps after the card shows.
struct WrappedRise: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 40)
            .onAppear {
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.6, bounce: 0.3).delay(0.1 * Double(index))) {
                    shown = true
                }
            }
    }
}

extension View {
    func wrappedRise(_ index: Int) -> some View { modifier(WrappedRise(index: index)) }
}
#endif
