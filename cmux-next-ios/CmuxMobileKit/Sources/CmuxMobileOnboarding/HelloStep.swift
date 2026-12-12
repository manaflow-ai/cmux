#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Setup's first page, right after sign-in: the cmux chevron, then a greeting for the time
/// of day with the person's first name, typed out behind the welcome's block cursor (the
/// terminal prompt cmux is), and one line under it. "Get started" moves on to the intro.
/// The cursor keeps blinking at the end of the line, as a prompt waits. The button is there
/// from the first frame: nothing has to finish playing before it can be pressed.
struct HelloStep: View {
    /// The signed-in person's name as the account has it (a full name, or the email when
    /// the account has no name).
    let name: String?
    let next: () -> Void
    @State private var start = Date.now
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let greeting = HelloGreeting(date: start, name: name)
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(spacing: 22) {
                CmuxLogoMark(chevronHeight: 40)
                    .onboardingRise(0)
                TimelineView(.animation(paused: reduceMotion)) { context in
                    let t = reduceMotion ? .infinity : context.date.timeIntervalSince(start)
                    typed(greeting.text, t: t)
                }
                .accessibilityElement()
                .accessibilityLabel(Text(greeting.text))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("setup.hello.title")
                Text("You're signed in. Let's get this iPhone ready.")
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(TypedLineReveal(after: reduceMotion ? 0 : HelloGreeting.typingEnd(greeting.text)))
            }
            .frame(maxWidth: 360)
            .padding(.horizontal, theme.metrics.sideMargin)
            .offset(y: -20)
            Spacer(minLength: 72)
            PrimaryCapsule("Get started", action: next)
                .accessibilityIdentifier("setup.hello.continue")
                .frame(maxWidth: 440)
                .padding(.horizontal, theme.metrics.sideMargin)
                .padding(.top, 12)
                .padding(.bottom, 24)
        }
        .background(theme.colors.bg.color.ignoresSafeArea())
        .toolbarVisibility(.hidden, for: .navigationBar)
        .onAppear { start = .now }
        #if DEBUG
        .onChange(of: DemoDirector.shared.serial) { if DemoDirector.shared.command == .setupContinue { next() } }
        #endif
    }

    /// The greeting typed up to `t`: the typed part, the cursor, and the rest laid out but
    /// clear, so the line wraps once, where it ends up, and never shifts while it types.
    private func typed(_ text: String, t: Double) -> some View {
        let count = HelloGreeting.typedCount(text, at: t)
        let index = text.index(text.startIndex, offsetBy: count)
        let cursorOn = HelloGreeting.cursorOn(text, at: t)
        // A slim block about the letters' cap height, as the welcome's cursor is beside "cmux".
        let cursor = Text(Image(systemName: "rectangle.portrait.fill"))
            .font(.system(.title3, weight: .regular))
            .foregroundStyle(OnboardingBrand.mid.opacity(cursorOn ? 1 : 0))
        let done = Text(verbatim: String(text[..<index])).foregroundStyle(theme.colors.label.color)
        let rest = Text(verbatim: String(text[index...])).foregroundStyle(Color.clear)
        return Text("\(done)\u{2009}\(cursor)\(rest)")
            .font(theme.type.welcomeTitle)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The line under the greeting: fades up once the greeting is typed.
private struct TypedLineReveal: ViewModifier {
    let after: Double
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 6)
            .onAppear {
                withAnimation(.spring(duration: 0.5, bounce: 0).delay(after)) { shown = true }
            }
    }
}

/// What the greeting says and when each letter shows.
struct HelloGreeting: Equatable {
    let text: String

    init(date: Date, name: String?, calendar: Calendar = .current) {
        let hour = calendar.component(.hour, from: date)
        let first = Self.firstName(name)
        text = switch (Self.part(of: hour), first) {
        case (.morning, let first?): String(localized: "Good morning, \(first).", comment: "Setup greeting, 5:00 to 11:59")
        case (.morning, nil): String(localized: "Good morning.", comment: "Setup greeting, 5:00 to 11:59, no name")
        case (.afternoon, let first?): String(localized: "Good afternoon, \(first).", comment: "Setup greeting, 12:00 to 16:59")
        case (.afternoon, nil): String(localized: "Good afternoon.", comment: "Setup greeting, 12:00 to 16:59, no name")
        case (.evening, let first?): String(localized: "Good evening, \(first).", comment: "Setup greeting, 17:00 to 21:59")
        case (.evening, nil): String(localized: "Good evening.", comment: "Setup greeting, 17:00 to 21:59, no name")
        case (.late, let first?): String(localized: "Up late, \(first)?", comment: "Setup greeting, 22:00 to 4:59")
        case (.late, nil): String(localized: "Up late?", comment: "Setup greeting, 22:00 to 4:59, no name")
        }
    }

    enum PartOfDay: Equatable { case morning, afternoon, evening, late }

    static func part(of hour: Int) -> PartOfDay {
        switch hour {
        case 5..<12: .morning
        case 12..<17: .afternoon
        case 17..<22: .evening
        default: .late
        }
    }

    /// The first word of a person's name; nil for an email or an empty name (an account
    /// with no name shows its email as its name).
    static func firstName(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              !name.contains("@"), name != "cmux user" else { return nil }
        return name.split(whereSeparator: \.isWhitespace).first.map(String.init)
    }

    // The cursor's rhythm: it shows at once, blinks once (0.53 s on, 0.53 s off is the
    // terminal's), types at 28 ms a letter, then blinks at the end of the line.
    static let firstType: Double = 0.62
    static let letter: Double = 0.028
    static let blink: Double = 0.53

    static func typingEnd(_ text: String) -> Double { firstType + letter * Double(text.count) }

    static func typedCount(_ text: String, at t: Double) -> Int {
        guard t.isFinite else { return text.count }
        return min(text.count, max(0, Int(((t - firstType) / letter).rounded(.down)) + 1))
    }

    static func cursorOn(_ text: String, at t: Double) -> Bool {
        guard t.isFinite else { return true }
        // Solid while typing; blinking before and after.
        if t >= firstType - 0.05, t < typingEnd(text) + blink { return true }
        return Int((t / blink).rounded(.down)) % 2 == 0
    }
}
#endif
