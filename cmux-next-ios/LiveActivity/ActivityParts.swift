import AppIntents
import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

/// The agent's mark in a tinted circle, with the phase's symbol as a badge when it is not
/// working: what leads the Lock Screen and the expanded island.
struct ActivityMark: View {
    let look: ActivityLook
    var size: CGFloat = 38

    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        ZStack {
            Circle().fill(look.tint.opacity(dimmed ? 0.14 : 0.2))
            look.agentImage
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(look.tint)
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) {
            if look.phase != .working {
                Image(systemName: look.phaseSymbol)
                    .font(.system(size: size * 0.36, weight: .bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, look.tint)
                    .background(Circle().fill(Color(uiColor: .systemBackground)).padding(1))
                    .offset(x: size * 0.08, y: size * 0.08)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(look.phase.activityLabel)
    }
}

/// Time since the turn started, counting up by itself (no update needed).
struct ElapsedTime: View {
    let start: Date

    var body: some View {
        Text(timerInterval: start...Date.distantFuture, countsDown: false)
            .monospacedDigit()
    }
}

/// A count of agents on a small capsule ("3"), shown only past one.
struct CountBadge: View {
    let count: Int
    let tint: Color

    var body: some View {
        Text(count, format: .number)
            .font(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(tint))
    }
}

/// The buttons that answer an ask: Deny / Allow (and Always when the ask allows it and there
/// is room) for a permission, up to three options for a question, else an Answer link that
/// opens it in the app. A button runs its intent in the app's process (SurfaceIntents).
struct AskButtons: View {
    let ask: ActivityAsk
    let tint: Color

    var body: some View {
        switch ask.kind {
        case .permission:
            ViewThatFits(in: .horizontal) {
                if ask.allowsAlways {
                    HStack(spacing: 8) { deny; always; allow }
                }
                HStack(spacing: 8) { deny; allow }
            }
        case .question:
            if ask.options.isEmpty {
                Link(destination: SurfaceRoute.ask(eventID: ask.eventID).url) {
                    AskButtonLabel(title: ActivityStrings.answer, symbol: "text.bubble.fill", prominent: true, tint: tint)
                }
            } else {
                HStack(spacing: 8) {
                    ForEach(0..<min(ask.options.count, ActivityAsk.maxButtons), id: \.self) { index in // visible-only: at most 3 options (ActivityAsk.maxButtons)
                        Button(intent: AnswerAskIntent(eventID: ask.eventID, option: index)) {
                            AskButtonLabel(title: ask.options[index], symbol: nil, prominent: false, tint: tint)
                        }
                        .buttonStyle(ActivityButtonStyle())
                    }
                }
            }
        }
    }

    private var deny: some View {
        Button(intent: DenyAskIntent(eventID: ask.eventID)) {
            AskButtonLabel(title: ActivityStrings.deny, symbol: nil, prominent: false, tint: tint)
        }
        .buttonStyle(ActivityButtonStyle())
    }

    private var always: some View {
        Button(intent: AllowAskIntent(eventID: ask.eventID, always: true)) {
            AskButtonLabel(title: ActivityStrings.always, symbol: nil, prominent: false, tint: tint)
        }
        .buttonStyle(ActivityButtonStyle())
    }

    private var allow: some View {
        Button(intent: AllowAskIntent(eventID: ask.eventID, always: false)) {
            AskButtonLabel(title: ActivityStrings.allow, symbol: nil, prominent: true, tint: tint)
        }
        .buttonStyle(ActivityButtonStyle())
    }
}

/// The answers draw their own capsule; the system draws a widget button's press, so the style
/// only passes the label through (SwiftUI's `.plain` would dim it).
struct ActivityButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// One answer's capsule: the main answer filled with the tint, the others quiet.
struct AskButtonLabel: View {
    let title: String
    let symbol: String?
    let prominent: Bool
    let tint: Color

    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol) }
            Text(title).lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(prominent ? AnyShapeStyle(Color.white) : AnyShapeStyle(HierarchicalShapeStyle.primary))
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 34)
        .background(Capsule().fill(prominent ? tint.opacity(dimmed ? 0.55 : 1) : Color.primary.opacity(dimmed ? 0.08 : 0.12)))
        .contentShape(Capsule())
    }
}

/// The quiet line a state that has not been updated in a while shows.
struct StaleLine: View {
    var body: some View {
        Label(ActivityStrings.stale, systemImage: "clock.arrow.circlepath")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
    }
}
