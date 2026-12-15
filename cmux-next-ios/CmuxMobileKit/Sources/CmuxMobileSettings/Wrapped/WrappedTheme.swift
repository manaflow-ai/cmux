#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// Wrapped's copy, from this module's string catalog.
func wl(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }

/// The colors of one card: the cmux accent hues (the desktop's ANSI accents) over a near-black
/// ground in dark mode, and over a warm paper ground in light mode.
struct WrappedPalette: Equatable {
    var base: Color
    var hues: [Color]
    var ink: Color
    var secondaryInk: Color
    var accent: Color

    static func of(_ card: WrappedCard, scheme: ColorScheme) -> WrappedPalette {
        let dark = scheme == .dark
        let (a, b) = card.hues
        let hueA = dark ? a.dark : a.light
        let hueB = dark ? b.dark : b.light
        return WrappedPalette(
            base: dark ? Color(wrappedHex: 0x07070A) : Color(wrappedHex: 0xF6F3EC),
            hues: [hueA, hueB],
            ink: dark ? .white : Color(wrappedHex: 0x0B0B0F),
            secondaryInk: dark ? .white.opacity(0.72) : Color(wrappedHex: 0x0B0B0F).opacity(0.68),
            accent: dark ? a.dark : a.deep)
    }
}

/// One accent hue in each appearance: `dark` glows on black, `light` is a pastel wash on paper, `deep`
/// is the readable ink of that hue on paper.
struct WrappedHue {
    var dark: Color
    var light: Color
    var deep: Color

    static let blue = WrappedHue(dark: Color(wrappedHex: 0x409CFF), light: Color(wrappedHex: 0xB9D9FF), deep: Color(wrappedHex: 0x0058BD))
    static let magenta = WrappedHue(dark: Color(wrappedHex: 0xFF6FD8), light: Color(wrappedHex: 0xFFC4EE), deep: Color(wrappedHex: 0xA61C77))
    static let cyan = WrappedHue(dark: Color(wrappedHex: 0x5AC8FA), light: Color(wrappedHex: 0xB8ECFF), deep: Color(wrappedHex: 0x006A86))
    static let green = WrappedHue(dark: Color(wrappedHex: 0x30D158), light: Color(wrappedHex: 0xBDF2C9), deep: Color(wrappedHex: 0x1A6E2F))
    static let yellow = WrappedHue(dark: Color(wrappedHex: 0xFFD60A), light: Color(wrappedHex: 0xFFEDA0), deep: Color(wrappedHex: 0x7A5900))
    static let red = WrappedHue(dark: Color(wrappedHex: 0xFF6961), light: Color(wrappedHex: 0xFFC9C4), deep: Color(wrappedHex: 0xB0231A))
}

extension WrappedCard {
    /// Each card's two hues: neighbours never share a lead hue.
    var hues: (WrappedHue, WrappedHue) {
        switch self {
        case .intro: (.magenta, .blue)
        case .fresh: (.cyan, .green)
        case .agents: (.blue, .cyan)
        case .turns: (.magenta, .red)
        case .rhythm: (.yellow, .green)
        case .busiestDay: (.red, .magenta)
        case .streak: (.green, .cyan)
        case .clock: (.blue, .magenta)
        case .projects: (.yellow, .red)
        case .harnesses: (.cyan, .blue)
        case .models: (.magenta, .yellow)
        case .pullRequests: (.green, .yellow)
        case .firstChat: (.red, .blue)
        case .setup: (.cyan, .magenta)
        case .summary: (.magenta, .cyan)
        }
    }
}

extension Color {
    init(wrappedHex hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The card's ground: a slow mesh of its two hues over the base, still when Reduce Motion is on.
struct WrappedBackground: View {
    let palette: WrappedPalette
    let animated: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if animated {
            TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                mesh(t: context.date.timeIntervalSinceReferenceDate)
            }
        } else {
            mesh(t: 0)
        }
    }

    private func mesh(t: Double) -> some View {
        let s = Float(sin(t * 0.35)) * 0.12
        let c = Float(cos(t * 0.27)) * 0.12
        let glow = scheme == .dark ? 0.85 : 1.0
        let a = palette.hues[0].opacity(glow)
        let b = palette.hues[1].opacity(glow)
        let base = palette.base
        return MeshGradient(
            width: 3, height: 3,
            points: [
                [0, 0], [0.5 + s, 0], [1, 0],
                [0, 0.45 + c], [0.5 - c, 0.5 + s], [1, 0.55 - s],
                [0, 1], [0.5 + c, 1], [1, 1],
            ],
            colors: [
                a, base, b,
                base, a.opacity(0.55), base,
                b, base, a,
            ])
        .overlay(GrainOverlay(dark: scheme == .dark))
        .ignoresSafeArea()
    }
}

/// A fine scanline texture: the terminal's own grain.
private struct GrainOverlay: View {
    let dark: Bool

    var body: some View {
        Canvas { context, size in
            var y: CGFloat = 0
            while y < size.height {
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                             with: .color(dark ? .white.opacity(0.025) : .black.opacity(0.025)))
                y += 3
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The terminal prompt eyebrow every card opens with: `❯ text`.
struct WrappedEyebrow: View {
    let text: String
    let palette: WrappedPalette

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "❯").foregroundStyle(palette.accent)
            Text(text).foregroundStyle(palette.secondaryInk)
        }
        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
        // A prompt line: it grows with the text size up to where it still reads as one command.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
    }
}

/// A number that counts up from zero once its card shows (at once with Reduce Motion).
struct WrappedCounter: View {
    let value: Int
    let palette: WrappedPalette
    var size: CGFloat = 112
    var suffix: String?
    @State private var shown = 0
    @ScaledMetric(relativeTo: .largeTitle) private var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(shown, format: .number)
                .contentTransition(.numericText(value: Double(shown)))
                .font(.system(size: min(size * scale, size * 1.6), weight: .black).width(.condensed))
                .monospacedDigit()
            if let suffix {
                Text(suffix)
                    .font(.system(.title, design: .default).weight(.heavy).width(.condensed))
            }
        }
        .foregroundStyle(palette.ink)
        .lineLimit(1)
        .minimumScaleFactor(0.35)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(value, format: .number) + Text(suffix.map { " " + $0 } ?? ""))
        .onAppear {
            guard shown != value else { return }
            if reduceMotion {
                shown = value
            } else {
                withAnimation(.snappy(duration: 1.4).delay(0.25)) { shown = value }
            }
        }
    }
}

/// Fades and lifts its content in, `index` steps after the card shows.
struct WrappedRise: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 18)
            .blur(radius: shown || reduceMotion ? 0 : 6)
            .onAppear {
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.7, bounce: 0.25).delay(0.12 * Double(index))) {
                    shown = true
                }
            }
    }
}

extension View {
    func wrappedRise(_ index: Int) -> some View { modifier(WrappedRise(index: index)) }
}
#endif
