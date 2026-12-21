import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

/// The Dynamic Island, monochrome like the system's: compact (the agent's glyph and count, then a
/// timer or the phase's mark), minimal (the glyph, or the phase's mark once it needs the person or
/// ends), and expanded (the glyph and agent over the big line, then the same answers as the Lock
/// Screen).
enum MacActivityIsland {
    static func make(look: ActivityLook, isStale: Bool) -> DynamicIsland {
        DynamicIsland {
            DynamicIslandExpandedRegion(.leading) {
                ExpandedLeading(look: look)
            }
            DynamicIslandExpandedRegion(.trailing) {
                ExpandedTrailing(look: look)
            }
            DynamicIslandExpandedRegion(.bottom) {
                ExpandedBottom(look: look, isStale: isStale)
            }
        } compactLeading: {
            CompactLeading(look: look)
        } compactTrailing: {
            CompactTrailing(look: look)
        } minimal: {
            Minimal(look: look)
        }
        .keylineTint(look.tint)
        .widgetURL(look.route.url)
    }
}

/// The glyph and who, at the island's top left: "Claude", or "3 agents" (the Mac is in the
/// bottom's quiet line only when there is room, so the name is never cut to "Clau…").
private struct ExpandedLeading: View {
    let look: ActivityLook

    var body: some View {
        HStack(spacing: 6) {
            AgentGlyph(look: look, size: 16)
            Text(look.count > 1 || look.state.agent == nil ? look.identity : (look.state.agent ?? ""))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(maxHeight: .infinity, alignment: .center)
        .padding(.leading, 6)
        .accessibilityElement(children: .combine)
    }
}

/// The timer while working, else the status word, at the island's top right.
private struct ExpandedTrailing: View {
    let look: ActivityLook

    var body: some View {
        StatusTrailing(look: look)
            .font(.subheadline.weight(.semibold))
            .frame(maxHeight: .infinity, alignment: .center)
            .padding(.trailing, 6)
    }
}

/// The big line, then the answers or a thin progress bar, as the Lock Screen shows them.
private struct ExpandedBottom: View {
    let look: ActivityLook
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(look.primary)
                .font(look.ask == nil ? .title3.weight(.semibold) : .headline)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .privacySensitive(look.detail != nil)
            if let ask = look.ask {
                AskButtons(ask: ask)
            } else if let progress = look.progress {
                ThinProgress(value: progress)
            }
            if isStale {
                StaleLine()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
        .padding(.top, 4)
        .environment(\.colorScheme, .dark)
    }
}

private struct CompactLeading: View {
    let look: ActivityLook

    var body: some View {
        HStack(spacing: 3) {
            look.agentImage
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(look.tint)
            if look.count > 1 {
                Text(look.count, format: .number)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(look.tint)
            }
        }
        .padding(.leading, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(look.headline)
    }
}

private struct CompactTrailing: View {
    let look: ActivityLook

    var body: some View {
        if let start = look.startedAt {
            ElapsedTime(start: start)
                .font(.caption.weight(.semibold))
                .foregroundStyle(look.tint)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 46, alignment: .trailing)
        } else if let progress = look.progress {
            ProgressView(value: progress)
                .progressViewStyle(.circular)
                .tint(look.tint)
        } else {
            Image(systemName: look.phaseSymbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(look.tint)
                .accessibilityLabel(look.phase.activityLabel)
        }
    }
}

private struct Minimal: View {
    let look: ActivityLook

    var body: some View {
        Group {
            if let progress = look.progress {
                ProgressView(value: progress) {
                    look.agentImage.font(.system(size: 10, weight: .semibold))
                }
                .progressViewStyle(.circular)
                .tint(look.tint)
            } else if look.phase == .working {
                look.agentImage
                    .font(.system(size: 14, weight: .semibold))
            } else {
                Image(systemName: look.phaseSymbol)
                    .font(.system(size: 15, weight: .semibold))
            }
        }
        .foregroundStyle(look.tint)
        .overlay(alignment: .topTrailing) {
            if look.count > 1 {
                Text(look.count, format: .number)
                    .font(.system(size: 9, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.black)
                    .padding(.horizontal, 3)
                    .frame(minWidth: 12, minHeight: 12)
                    .background(Capsule().fill(look.tint))
                    .offset(x: 6, y: -6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(look.headline)
    }
}
