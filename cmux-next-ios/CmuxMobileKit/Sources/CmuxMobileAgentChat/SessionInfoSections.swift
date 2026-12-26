#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import SwiftUI
import UIKit

/// Session Info's top card: the agent's brand mark on a rounded tile, the chat's title, and the
/// agent and workspace it runs in. At accessibility text sizes the text goes under the mark so the
/// title has the row's whole width.
struct SessionInfoHeader: View {
    let store: AgentChatStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var tile: CGFloat = 52

    var body: some View {
        let side = min(tile, 88)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
        layout {
            AgentBrandMark(agent: AgentSenderIcon.family(store.summary.harness), size: (side * 0.56).rounded(), style: .brand)
                .frame(width: side, height: side)
                .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: side * 0.26, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(store.displayTitle)
                    .font(.title3.weight(.semibold))
                Text("\(store.summary.agentName) · \(store.summary.workspaceTitle)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.info.header")
    }
}

/// The context window this chat uses (the store's `usage_update`, the reading the composer's meter
/// showed before it moved here): the share used, the tokens of the window, and a capacity bar in
/// the user's accent that turns orange at 80 %.
struct SessionContextUsageRow: View {
    let usage: ContextUsage
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            layout {
                Text("\(usage.percent)% used")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .contentTransition(.numericText(value: Double(usage.percent)))
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Text(usage.tokensLabel)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            // A drawn capacity bar: the system's linear Gauge drew its label over the bar in a
            // List row even with `.labelsHidden()` (simulator, 2026-12-17).
            Capsule()
                .fill(Color(uiColor: .tertiarySystemFill))
                .frame(height: 8)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule()
                            .fill(tint)
                            .frame(width: max(8, proxy.size.width * min(max(usage.fraction, 0), 1)))
                    }
                }
                .clipShape(.capsule)
                .animation(.cmuxMobileSmooth.unlessReduceMotion, value: usage.fraction)
            if usage.isNearlyFull {
                Label("Nearly full", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context used")
        .accessibilityValue(Text(usage.isNearlyFull
            ? "\(usage.percent) percent, \(usage.tokensLabel), nearly full"
            : "\(usage.percent) percent, \(usage.tokensLabel)"))
        .accessibilityIdentifier("chat.info.context")
    }

    /// The user's accent (Settings > Appearance > Accent color), orange once nearly full.
    private var tint: Color { usage.isNearlyFull ? .orange : .cmuxMobileAccent }
}
#endif
