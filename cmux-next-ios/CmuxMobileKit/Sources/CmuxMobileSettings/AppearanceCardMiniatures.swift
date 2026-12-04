#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

// The miniatures of cmux's own appearance card directions (``AppearanceCardStyle``, I39). Each one
// draws a piece of cmux (a terminal, a workspace window, the chevron, a command line, glass over the
// icon's colors) in the card's look, and lights it when it is the chosen look. They are pictures: the
// card's button carries the name and the selected trait.

/// `prompt`: a terminal. The chosen card's prompt chevrons take the icon's gradient and its cursor is
/// solid (a focused terminal; it blinks as it takes focus); the others' cursors are hollow (an unfocused
/// one). System is two panes split side by side, as a cmux split.
struct PromptCard: View {
    let mode: AppearanceMode
    let selected: Bool

    var body: some View {
        switch mode {
        case .light: TerminalPane(palette: .light, focused: selected, compact: false)
        case .dark: TerminalPane(palette: .dark, focused: selected, compact: false)
        case .system:
            HStack(spacing: 0) {
                TerminalPane(palette: .light, focused: selected, compact: true)
                Rectangle().fill(Color(hex: "#8E8E93").opacity(0.55)).frame(width: 1)
                TerminalPane(palette: .dark, focused: selected, compact: true)
            }
        }
    }
}

private struct TerminalPane: View {
    let palette: CardPalette
    let focused: Bool
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                PromptMark(lit: focused, palette: palette)
                if compact {
                    Capsule().fill(palette.ink.opacity(0.8)).frame(width: 16, height: 3)
                } else {
                    Text(verbatim: "cmux")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.ink)
                        .fixedSize()
                }
            }
            Capsule().fill(palette.dim).frame(width: compact ? 24 : 48, height: 3)
            Capsule().fill(palette.dim.opacity(0.7)).frame(width: compact ? 14 : 30, height: 3)
            HStack(spacing: 4) {
                PromptMark(lit: focused, palette: palette)
                TerminalCursor(color: palette.ink, focused: focused)
            }
        }
        .padding(compact ? 7 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.page)
    }
}

/// The prompt's `›`: the cmux chevron, in the icon's gradient when lit.
private struct PromptMark: View {
    let lit: Bool
    let palette: CardPalette

    var body: some View {
        CmuxMark()
            .fill(lit ? AnyShapeStyle(CardPalette.brand) : AnyShapeStyle(palette.dim))
            .frame(width: 5, height: 7)
    }
}

/// A block cursor: solid in a focused terminal, hollow in an unfocused one, as a terminal draws it. A
/// cursor that takes focus blinks twice and then holds (none with Reduce Motion): a fixed run of
/// redraws, so Settings never redraws on a timer while it is open.
private struct TerminalCursor: View {
    let color: Color
    let focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !focused {
            RoundedRectangle(cornerRadius: 1).strokeBorder(color.opacity(0.55), lineWidth: 1).frame(width: 6, height: 10)
        } else if reduceMotion {
            block(lit: true)
        } else {
            FocusBlink { lit in block(lit: lit) }
        }
    }

    private func block(lit: Bool) -> some View {
        RoundedRectangle(cornerRadius: 1).fill(color.opacity(lit ? 1 : 0.35)).frame(width: 6, height: 10)
    }
}

/// On, off, on, off, on, a step every 0.4 s from when the cursor took focus, then on for good: four
/// toggles in a task that ends (and ends lit if the card leaves first), never a timer.
private struct FocusBlink<Content: View>: View {
    let content: (Bool) -> Content
    @State private var lit = true

    init(@ViewBuilder content: @escaping (Bool) -> Content) { self.content = content }

    static var step: Duration { .milliseconds(400) }
    static var toggles: Int { 4 }

    var body: some View {
        content(lit)
            .task {
                defer { lit = true }
                for _ in 0..<Self.toggles {
                    // wakeup-allow: four bounded, cancellable 0.4 s steps of a cursor's focus blink, then done.
                    try? await Task.sleep(for: Self.step)
                    guard !Task.isCancelled else { return }
                    lit.toggle()
                }
            }
    }
}

/// `workspace`: a cmux window on the Mac: traffic lights and a tab, a sidebar of agents and a pane.
/// The chosen card's window is the key window: its traffic lights and its agents' status dots are in
/// color; the others are an inactive window, all gray. System is a light and a dark window on a desk.
struct WorkspaceCard: View {
    let mode: AppearanceMode
    let selected: Bool

    var body: some View {
        switch mode {
        case .light: MiniWindow(palette: .light, key: selected, scale: 1)
        case .dark: MiniWindow(palette: .dark, key: selected, scale: 1)
        case .system:
            GeometryReader { proxy in
                let width = proxy.size.width * 0.7, height = proxy.size.height * 0.68
                ZStack {
                    LinearGradient(colors: [Color(hex: "#C9D3E6"), Color(hex: "#59607A")], startPoint: .top, endPoint: .bottom)
                    MiniWindow(palette: .light, key: selected, scale: 0.8)
                        .frame(width: width, height: height)
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))
                        .offset(x: -proxy.size.width * 0.11, y: -proxy.size.height * 0.1)
                    MiniWindow(palette: .dark, key: selected, scale: 0.8)
                        .frame(width: width, height: height)
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5) }
                        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                        .offset(x: proxy.size.width * 0.11, y: proxy.size.height * 0.12)
                }
            }
        }
    }
}

private struct MiniWindow: View {
    let palette: CardPalette
    let key: Bool
    let scale: CGFloat

    private static let lights = ["#FF5F57", "#FEBC2E", "#28C840"]
    /// Done, needs you, working.
    private static let statuses = ["#30D158", "#FF9F0A", "#06CDFF"]

    var body: some View {
        let s = scale
        VStack(spacing: 0) {
            HStack(spacing: 3 * s) {
                // visible-only: three fixed traffic lights (distinct literals), not a list of data.
                ForEach(Self.lights, id: \.self) { hex in
                    Circle().fill(key ? Color(hex: hex) : palette.faint).frame(width: 4.5 * s, height: 4.5 * s)
                }
                RoundedRectangle(cornerRadius: 2.5 * s, style: .continuous)
                    .fill(palette.page)
                    .frame(width: 24 * s, height: 7 * s)
                    .overlay { Capsule().fill(palette.dim).frame(width: 12 * s, height: 2 * s) }
                    .padding(.leading, 5 * s)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6 * s)
            .frame(height: 13 * s)
            .background(palette.chrome)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5 * s) {
                    // visible-only: three fixed sidebar rows (distinct literals), not a list of data.
                    ForEach(Self.statuses, id: \.self) { hex in
                        HStack(spacing: 3 * s) {
                            Circle().fill(key ? Color(hex: hex) : palette.dim).frame(width: 4 * s, height: 4 * s)
                            Capsule().fill(palette.faint).frame(width: 13 * s, height: 2.5 * s)
                        }
                    }
                }
                .padding(.horizontal, 5 * s)
                .padding(.vertical, 6 * s)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(palette.chrome.opacity(0.55))
                VStack(alignment: .leading, spacing: 4 * s) {
                    HStack(spacing: 3 * s) {
                        CmuxMark()
                            .fill(key ? AnyShapeStyle(CardPalette.brand) : AnyShapeStyle(palette.dim))
                            .frame(width: 4 * s, height: 6 * s)
                        Capsule().fill(palette.ink.opacity(0.75)).frame(width: 20 * s, height: 2.5 * s)
                    }
                    Capsule().fill(palette.dim).frame(width: 28 * s, height: 2.5 * s)
                    Capsule().fill(palette.dim.opacity(0.7)).frame(width: 18 * s, height: 2.5 * s)
                }
                .padding(6 * s)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.page)
            }
        }
        // The window's own page under its translucent sidebar, never the Settings row behind the card.
        .background(palette.page)
    }
}

/// `chevron`: the cmux chevron alone on the card's page. The chosen card's chevron lights in the icon's
/// gradient with its glow; the others are gray. System's light and dark halves meet along a chevron,
/// which lights when System is chosen.
struct ChevronCard: View {
    let mode: AppearanceMode
    let selected: Bool

    var body: some View {
        switch mode {
        case .light: page(.light)
        case .dark: page(.dark)
        case .system:
            ZStack {
                CardPalette.light.page
                CardPalette.dark.page.clipShape(ChevronSplit(edgeOnly: false))
                ChevronSplit(edgeOnly: true)
                    .stroke(selected ? AnyShapeStyle(CardPalette.brand) : AnyShapeStyle(Color(hex: "#8E8E93").opacity(0.5)),
                            style: StrokeStyle(lineWidth: selected ? 3 : 1, lineCap: .round, lineJoin: .round))
                    .shadow(color: CardPalette.glow.opacity(selected ? 0.6 : 0), radius: 5)
            }
        }
    }

    private func page(_ palette: CardPalette) -> some View {
        ZStack {
            palette.page
            CmuxMark()
                .fill(selected ? AnyShapeStyle(CardPalette.brand) : AnyShapeStyle(palette.dim))
                .frame(width: 20, height: 28)
                .shadow(color: CardPalette.glow.opacity(selected ? 0.55 : 0), radius: 7)
        }
    }
}

/// The edge where System's chevron card turns from light to dark: a `›` through the middle, or the
/// dark region right of it.
struct ChevronSplit: Shape {
    let edgeOnly: Bool

    func path(in rect: CGRect) -> Path {
        let top = CGPoint(x: rect.minX + rect.width * 0.4, y: rect.minY)
        let point = CGPoint(x: rect.minX + rect.width * 0.62, y: rect.midY)
        let bottom = CGPoint(x: rect.minX + rect.width * 0.4, y: rect.maxY)
        var path = Path()
        path.move(to: top)
        path.addLine(to: point)
        path.addLine(to: bottom)
        guard !edgeOnly else { return path }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

/// `type`: the look's name set in monospace as a command line. The chosen one stands behind the
/// prompt chevron, in the ink, with a cursor; the others are muted (still readable: the name is the
/// card's only label). System's name is cut across the
/// middle: its top half dark on light, its bottom half light on dark.
struct TypeCard: View {
    let mode: AppearanceMode
    let selected: Bool
    let nameSize: CGFloat

    var body: some View {
        switch mode {
        case .light: line(.light).background(CardPalette.light.page)
        case .dark: line(.dark).background(CardPalette.dark.page)
        case .system:
            ZStack {
                VStack(spacing: 0) {
                    CardPalette.light.page
                    CardPalette.dark.page
                }
                line(.light).mask {
                    VStack(spacing: 0) {
                        Color.black
                        Color.clear
                    }
                }
                line(.dark).mask {
                    VStack(spacing: 0) {
                        Color.clear
                        Color.black
                    }
                }
            }
        }
    }

    private func line(_ palette: CardPalette) -> some View {
        HStack(spacing: nameSize * 0.3) {
            CmuxMark()
                .fill(CardPalette.brand)
                .frame(width: nameSize * 0.48, height: nameSize * 0.68)
                .opacity(selected ? 1 : 0)
            Text(verbatim: mode.title.lowercased())
                .font(.system(size: nameSize, weight: selected ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(selected ? palette.ink : palette.muted)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            RoundedRectangle(cornerRadius: 1)
                .fill(palette.ink)
                .frame(width: nameSize * 0.55, height: nameSize * 1.05)
                .opacity(selected ? 1 : 0)
        }
        .padding(.horizontal, nameSize * 0.7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

/// `glass`: a Liquid Glass pane with a prompt over a wallpaper in the icon's colors, by day for Light
/// and by night for Dark. The chosen card's prompt chevron lights. System's wallpaper runs from day at
/// the top to night at the bottom, and its glass follows the phone's own look.
struct GlassCard: View {
    let mode: AppearanceMode
    let selected: Bool

    var body: some View {
        ZStack {
            wallpaper
            pane
        }
    }

    @ViewBuilder private var pane: some View {
        switch mode {
        case .light: GlassPane(lit: selected).environment(\.colorScheme, .light)
        case .dark: GlassPane(lit: selected).environment(\.colorScheme, .dark)
        case .system: GlassPane(lit: selected)
        }
    }

    private var wallpaper: some View {
        let colors: [Color] = switch mode {
        case .light: [Color(hex: "#C8F1FF"), Color(hex: "#C9D2FF"), Color(hex: "#F3EAFF")]
        case .dark: [Color(hex: "#003049"), Color(hex: "#151A5E"), Color(hex: "#05060F")]
        case .system: [Color(hex: "#C8F1FF"), Color(hex: "#8EA2EE"), Color(hex: "#151A5E"), Color(hex: "#05060F")]
        }
        let start: UnitPoint = mode == .system ? .top : .topLeading
        let end: UnitPoint = mode == .system ? .bottom : .bottomTrailing
        return ZStack {
            LinearGradient(colors: colors, startPoint: start, endPoint: end)
            Circle().fill(Color(hex: "#06CDFF").opacity(mode == .dark ? 0.55 : 0.45)).frame(width: 40, height: 40)
                .blur(radius: 14).offset(x: -28, y: -18)
            Circle().fill(Color(hex: "#536DF3").opacity(mode == .light ? 0.45 : 0.6)).frame(width: 46, height: 46)
                .blur(radius: 16).offset(x: 30, y: 20)
        }
    }
}

private struct GlassPane: View {
    let lit: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                CmuxMark()
                    .fill(lit ? AnyShapeStyle(CardPalette.brand) : AnyShapeStyle(Color.secondary))
                    .frame(width: 5, height: 7)
                Capsule().fill(Color.primary.opacity(0.6)).frame(width: 26, height: 3)
            }
            Capsule().fill(Color.primary.opacity(0.28)).frame(width: 38, height: 3)
        }
        .padding(9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassEffect(.regular, in: .rect(cornerRadius: 9, style: .continuous))
        .padding(10)
    }
}
#endif
