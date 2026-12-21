import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

/// The Dynamic Island: compact (the agent and its count, then a timer or the phase's mark),
/// minimal (the phase's mark with a count badge), and expanded (the agent's mark, the headline
/// over the Mac and workspace, a timer or the phase, then the detail and the same answers as the
/// Lock Screen).
enum MacActivityIsland {
    static func make(look: ActivityLook, isStale: Bool) -> DynamicIsland {
        DynamicIsland {
            DynamicIslandExpandedRegion(.leading) {
                ExpandedLeading(look: look)
            }
            DynamicIslandExpandedRegion(.trailing) {
                ExpandedTrailing(look: look)
            }
            DynamicIslandExpandedRegion(.center) {
                ExpandedCenter(look: look)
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

/// The agent's mark only: the leading region is too narrow for a name beside it (the name
/// was cut to "Clau…"), so the name and the Mac sit under the headline in the center.
private struct ExpandedLeading: View {
    let look: ActivityLook

    var body: some View {
        ActivityMark(look: look, size: 34)
            .frame(maxHeight: .infinity)
            .padding(.leading, 4)
            .accessibilityHidden(true)
    }
}

/// The headline, then where it runs ("Studio · cmux"), as the Lock Screen shows them.
private struct ExpandedCenter: View {
    let look: ActivityLook

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(look.headline)
                .font(.headline)
                .lineLimit(1)
            Text(look.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ExpandedTrailing: View {
    let look: ActivityLook

    var body: some View {
        Group {
            if let start = look.startedAt {
                ElapsedTime(start: start)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(look.tint)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 64, alignment: .trailing)
            } else if look.count > 1 {
                CountBadge(count: look.count, tint: look.tint)
            } else {
                Image(systemName: look.phaseSymbol)
                    .font(.title3)
                    .foregroundStyle(look.tint)
                    .accessibilityLabel(look.phase.activityLabel)
            }
        }
        .frame(maxHeight: .infinity)
        .padding(.trailing, 4)
    }
}

private struct ExpandedBottom: View {
    let look: ActivityLook
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let detail = look.detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(look.ask == nil ? 2 : 1)
                    .privacySensitive()
            }
            if let ask = look.ask {
                AskButtons(ask: ask, tint: look.tint)
            } else if let progress = look.progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(look.tint)
            }
            if isStale {
                StaleLine()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, 2)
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
