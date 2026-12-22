import AppIntents
import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

/// The agent's mark, bare: white while it works, the phase's color when it needs the person,
/// finished or failed. No circle or badge; the status word beside it says the rest.
struct AgentGlyph: View {
    let look: ActivityLook
    var size: CGFloat = 15

    var body: some View {
        look.agentImage
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(look.tint)
            .accessibilityHidden(true)
    }
}

/// The quiet line that heads the card: the glyph, who and where, then the timer while working or
/// the status word ("Needs you", "Done", "Failed") in the phase's color.
struct IdentityRow: View {
    let look: ActivityLook

    var body: some View {
        HStack(spacing: 6) {
            AgentGlyph(look: look)
            Text(look.identity)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
            Spacer(minLength: 6)
            StatusTrailing(look: look)
                .font(.footnote.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }
}

/// A timer while the turn runs, else the status word (with the done time once finished).
struct StatusTrailing: View {
    let look: ActivityLook

    var body: some View {
        if let start = look.startedAt {
            ElapsedTime(start: start)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 64, alignment: .trailing)
        } else if let word = look.statusWord {
            HStack(spacing: 4) {
                if look.phase == .needsYou {
                    Circle().fill(look.tint).frame(width: 6, height: 6)
                }
                Text(word).foregroundStyle(look.tint)
                if look.phase != .needsYou, let at = look.updatedAt {
                    Text(at, style: .time).foregroundStyle(.white.opacity(0.4))
                }
            }
            .lineLimit(1)
        }
    }
}

/// A thin white bar, the way the system draws a background task's progress.
struct ThinProgress: View {
    let value: Double

    var body: some View {
        ProgressView(value: min(max(value, 0), 1))
            .progressViewStyle(.linear)
            .tint(.white)
            .background(Capsule().fill(.white.opacity(0.18)))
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

/// The buttons that answer an ask: Deny / Allow (and Always when the ask allows it and there
/// is room) for a permission, up to three options for a question, else an Answer link that
/// opens it in the app. A button runs its intent in the app's process (SurfaceIntents).
struct AskButtons: View {
    let ask: ActivityAsk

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
                    AskButtonLabel(title: ActivityStrings.answer, symbol: "arrow.up.right", prominent: true)
                }
            } else {
                // Each option whole when the row has room (a long one takes more of it), else equal
                // widths with the middle elided ("feat-c…-next"), as branch and file names read best.
                ViewThatFits(in: .horizontal) {
                    options(whole: true)
                    options(whole: false)
                }
            }
        }
    }

    private func options(whole: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<min(ask.options.count, ActivityAsk.maxButtons), id: \.self) { index in // visible-only: at most 3 options (ActivityAsk.maxButtons)
                Button(intent: AnswerAskIntent(eventID: ask.eventID, option: index)) {
                    AskButtonLabel(title: ask.options[index], symbol: nil, prominent: false, whole: whole)
                }
                .buttonStyle(ActivityButtonStyle())
            }
        }
    }

    private var deny: some View {
        Button(intent: DenyAskIntent(eventID: ask.eventID)) {
            AskButtonLabel(title: ActivityStrings.deny, symbol: "xmark", prominent: false)
        }
        .buttonStyle(ActivityButtonStyle())
    }

    private var always: some View {
        Button(intent: AllowAskIntent(eventID: ask.eventID, always: true)) {
            AskButtonLabel(title: ActivityStrings.always, symbol: nil, prominent: false)
        }
        .buttonStyle(ActivityButtonStyle())
    }

    private var allow: some View {
        Button(intent: AllowAskIntent(eventID: ask.eventID, always: false)) {
            AskButtonLabel(title: ActivityStrings.allow, symbol: "checkmark", prominent: true)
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

/// One answer's capsule, monochrome like the system's own: the main answer white with black text,
/// the others a quiet gray.
struct AskButtonLabel: View {
    let title: String
    let symbol: String?
    let prominent: Bool
    /// The title at its full width (the row checks it fits), not shrunk or elided.
    var whole = false

    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.footnote.weight(.bold)) }
            if whole {
                Text(title).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            } else {
                Text(title).lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle)
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(prominent ? Color.black : Color.white)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 36)
        .background(Capsule().fill(prominent ? Color.white.opacity(dimmed ? 0.7 : 1) : Color.white.opacity(dimmed ? 0.1 : 0.16)))
        .contentShape(Capsule())
    }
}

/// The quiet line a state that has not been updated in a while shows.
struct StaleLine: View {
    var body: some View {
        Label(ActivityStrings.stale, systemImage: "clock.arrow.circlepath")
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.4))
            .lineLimit(1)
    }
}
