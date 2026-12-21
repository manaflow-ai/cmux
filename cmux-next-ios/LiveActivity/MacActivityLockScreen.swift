import CmuxMobileSurfaces
import SwiftUI
import WidgetKit

/// The Lock Screen banner (also StandBy's and a notification banner's), drawn like the Dynamic
/// Island it expands from: a black card on every wallpaper, white type, color only for a state
/// that needs the person or has ended. A quiet line names the agent and the Mac; the big line is
/// what it is doing or asking; then a thin progress bar while working or the answers while the
/// Mac waits. Kept inside the 160 pt the Lock Screen allows.
struct MacActivityLockScreenView: View {
    let look: ActivityLook
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            IdentityRow(look: look)
            Text(look.primary)
                .font(look.ask == nil ? .title3.weight(.semibold) : .headline)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .privacySensitive(look.detail != nil)
            if let ask = look.ask {
                AskButtons(ask: ask)
                    .padding(.top, 4)
            } else if let progress = look.progress {
                ThinProgress(value: progress)
                    .padding(.top, 4)
            }
            if isStale {
                StaleLine()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .environment(\.colorScheme, .dark)
        .activityBackgroundTint(.black)
        .activitySystemActionForegroundColor(.white)
    }
}

/// The small family (the Watch Smart Stack, CarPlay): the glyph and status, then the big line;
/// no buttons (a tap opens the app on the iPhone).
struct MacActivitySmallView: View {
    let look: ActivityLook
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                AgentGlyph(look: look, size: 12)
                StatusTrailing(look: look)
                    .font(.caption2.weight(.semibold))
                Spacer(minLength: 0)
            }
            Text(look.primary)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .privacySensitive(look.detail != nil)
            if isStale {
                Text(ActivityStrings.stale)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .environment(\.colorScheme, .dark)
    }
}
