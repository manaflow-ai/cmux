#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The app icon's colour ramp (cyan to indigo) as a SwiftUI gradient: the welcome cursor's,
/// the chevron's, and now setup's accents (the progress fill, the greeting's cursor, the finale).
enum OnboardingBrand {
    static let gradient = Gradient(stops: Chevron.ramp)
    /// The ramp's middle, for a single-colour accent (a glyph inside text).
    static let mid = Color(red: 0x2A / 255, green: 0xA0 / 255, blue: 0xF9 / 255)

    static var horizontal: LinearGradient {
        LinearGradient(gradient: gradient, startPoint: .leading, endPoint: .trailing)
    }
}

// MARK: Entrance

/// Setup's page entrance: each piece fades in, rises 12 pt and sharpens from a slight blur,
/// in reading order (`order` 0, 1, 2… a step of 70 ms), once per page. Buttons never take
/// it: an action is there and hittable from the page's first frame. Reduce Motion: a short
/// crossfade with no rise or blur.
struct OnboardingRise: ViewModifier {
    let order: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The delay before the first piece: lets a push transition get under way first.
    static let lead: Double = 0.08
    static let step: Double = 0.07

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 12)
            .blur(radius: shown || reduceMotion ? 0 : 6)
            .onAppear {
                guard !shown else { return }
                let delay = Self.lead + Self.step * Double(order)
                let animation: Animation = reduceMotion
                    ? .easeOut(duration: 0.2)
                    : .spring(duration: 0.6, bounce: 0).delay(delay)
                withAnimation(animation) { shown = true }
            }
    }
}

extension View {
    /// Setup's staggered entrance (`OnboardingRise`).
    func onboardingRise(_ order: Int) -> some View { modifier(OnboardingRise(order: order)) }
}

// MARK: Progress

/// Where setup is: one capsule per planned page after the greeting, the pages passed and
/// the current one filled with the icon's ramp. It sits in the navigation bar's middle and
/// stays put while pages push under it, so the journey reads as one; the fill slides on.
struct SetupProgressBar: View {
    /// The pages it counts.
    let count: Int
    /// The current page's index among them (0-based).
    let index: Int

    var body: some View {
        HStack(spacing: 5) {
            // visible-only: one capsule per planned setup page, at most seven.
            ForEach(0..<max(count, 1), id: \.self) { segment in
                Capsule()
                    .fill(theme.colors.label3.color.opacity(0.45))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(OnboardingBrand.horizontal)
                            .scaleEffect(x: segment <= index ? 1 : 0.0001, y: 1, anchor: .leading)
                    }
                    .frame(width: segment == index ? 26 : 16, height: 4)
            }
        }
        .animation(.spring(duration: 0.55, bounce: 0.1).unlessReduceMotion, value: index)
        .animation(.spring(duration: 0.55, bounce: 0).unlessReduceMotion, value: count)
        .accessibilityElement()
        .accessibilityLabel(Text("Setup progress", bundle: .module))
        .accessibilityValue(Text("Step \(index + 1) of \(max(count, 1))", bundle: .module))
        .accessibilityIdentifier("setup.progress")
    }
}

// MARK: Finale

/// Setup's last beat before Home: the chevron blooms out of a ring of light, a short line
/// says you are set, and the app takes over. About 1.3 s; a tap ends it at once. Reduce
/// Motion: the mark and the line, still, for half a second.
struct SetupFinale: View {
    let done: () -> Void
    @State private var start = Date.now
    @State private var ended = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let duration: Double = 1.35

    var body: some View {
        ZStack {
            theme.colors.bg.color.ignoresSafeArea()
            TimelineView(.animation(paused: reduceMotion)) { context in
                let t = reduceMotion ? 1 : context.date.timeIntervalSince(start)
                content(t: t)
            }
        }
        .contentShape(.rect)
        .onTapGesture { end() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("You're all set", bundle: .module))
        .accessibilityIdentifier("setup.finale")
        .task {
            start = .now
            theme.haptics.impactLight()
            try? await Task.sleep(for: .seconds(reduceMotion ? 0.5 : Self.duration))
            end()
        }
    }

    private func end() {
        guard !ended else { return }
        ended = true
        done()
    }

    private func content(t: Double) -> some View {
        typealias E = IntroEase
        let mark = E.spring(t, duration: 0.7, bounce: 0.32)
        let ring = E.out(E.seg(t, 0.05, 0.75))
        let rays = E.out(E.seg(t, 0.12, 0.62))
        let raysFade = 1 - E.seg(t, 0.5, 0.85)
        let line = E.out(E.seg(t, 0.32, 0.72))
        return VStack(spacing: 26) {
            ZStack {
                // A ring of the icon's light spreads and fades behind the mark.
                Circle()
                    .stroke(AngularGradient(gradient: OnboardingBrand.gradient, center: .center), lineWidth: 2)
                    .frame(width: 96, height: 96)
                    .scaleEffect(0.6 + 1.1 * ring)
                    .opacity(0.9 * (1 - ring))
                // Eight short rays, the burst of a finished task.
                ForEach(0..<8, id: \.self) { ray in
                    Capsule()
                        .fill(OnboardingBrand.horizontal)
                        .frame(width: 3, height: 12)
                        .offset(y: -(46 + 18 * rays))
                        .rotationEffect(.degrees(Double(ray) * 45 + 22.5))
                        .opacity(rays > 0 ? raysFade : 0)
                }
                CmuxLogoMark(chevronHeight: 56)
                    .scaleEffect(0.4 + 0.6 * mark)
                    .opacity(min(1, mark * 1.6))
            }
            .frame(width: 160, height: 160)
            Text("You're all set", bundle: .module)
                .font(theme.type.welcomeTitle)
                .foregroundStyle(theme.colors.label)
                .opacity(line)
                .offset(y: 8 * (1 - line))
        }
        .offset(y: -24)
    }
}
#endif
