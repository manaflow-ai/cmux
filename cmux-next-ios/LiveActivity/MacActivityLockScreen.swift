import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

/// The Lock Screen banner (also StandBy's and a notification banner's): the agent's mark, the
/// headline and the Mac, the detail line, then a progress bar while working or the answers
/// while the Mac waits. Kept inside the 160 pt the Lock Screen allows: one detail line when
/// buttons follow, Dynamic Type capped where the layout would be cut.
struct MacActivityLockScreenView: View {
    let look: ActivityLook
    let isStale: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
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
                    .tint(look.tint.opacity(dimmed ? 0.6 : 1))
            }
            if isStale {
                StaleLine()
            }
        }
        .padding(16)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .activityBackgroundTint(colorScheme == .dark ? Color.black.opacity(0.55) : Color.white.opacity(0.72))
        .activitySystemActionForegroundColor(.primary)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ActivityMark(look: look)
            VStack(alignment: .leading, spacing: 2) {
                // A long headline ("Codex stopped with an error") shrinks a little, then wraps,
                // rather than losing its last word beside the timestamp.
                Text(look.headline)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                Text(look.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            trailing
        }
    }

    @ViewBuilder private var trailing: some View {
        if let start = look.startedAt {
            ElapsedTime(start: start)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 72, alignment: .trailing)
        } else if look.count > 1 {
            CountBadge(count: look.count, tint: look.tint)
        } else if look.phase == .done || look.phase == .failed, let at = look.updatedAt {
            Text(at, style: .time)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The small family (the Watch Smart Stack, CarPlay): the mark, the headline and one line of
/// status, no buttons (a tap opens the app on the iPhone).
struct MacActivitySmallView: View {
    let look: ActivityLook
    let isStale: Bool

    var body: some View {
        HStack(spacing: 8) {
            ActivityMark(look: look, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(look.headline)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
                Group {
                    if let start = look.startedAt {
                        ElapsedTime(start: start)
                    } else if isStale {
                        Text(ActivityStrings.stale)
                    } else {
                        Text(look.attributes.macName)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
    }
}
