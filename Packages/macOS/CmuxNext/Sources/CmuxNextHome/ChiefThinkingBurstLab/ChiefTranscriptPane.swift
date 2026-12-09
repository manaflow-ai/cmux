import MessagesLabHome
import SwiftUI

/// One transcript in one direction. Messages stack from the top (a short conversation sits under the
/// column header, never pushed to the bottom); the view scrolls to the newest row only once rows
/// overflow. Every column reads the same store, so all five move on the same frame.
struct ChiefTranscriptPane: View {
    let store: ChiefThinkingBurstLabStore
    let style: HomeThinkingPresentationStyle
    let compact: Bool
    let maxContentWidth: CGFloat?
    @Namespace private var morph
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var bottomID: String { "chief-bottom-\(style.rawValue)" }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    let messages = store.messages
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        row(message, previous: index > 0 ? messages[index - 1] : nil,
                            next: index + 1 < messages.count ? messages[index + 1] : nil,
                            isFirst: index == 0, isLast: index == messages.count - 1)
                    }
                    liveSlot
                    Color.clear
                        .frame(height: style == .composerDock ? composerDockClearance : 14)
                        .id(bottomID)
                }
                .padding(.horizontal, compact ? 10 : 24)
                .padding(.top, compact ? 12 : 16)
                .frame(maxWidth: maxContentWidth ?? .infinity)
                .frame(maxWidth: .infinity)
                .animation(LabMotion.animation(LabMotion.settle, reduceMotion: reduceMotion), value: store.scrollVersion)
            }
            .onChange(of: store.scrollVersion) { _, _ in
                if reduceMotion {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                } else {
                    withAnimation(LabMotion.settle) { proxy.scrollTo(bottomID, anchor: .bottom) }
                }
            }
            .onAppear { proxy.scrollTo(bottomID, anchor: .bottom) }
        }
        .overlay {
            if style == .composerDock {
                ComposerDockView(store: store, compact: compact)
            }
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private func row(_ message: LabMessage, previous: LabMessage?, next: LabMessage?, isFirst: Bool, isLast: Bool) -> some View {
        let joinsAbove = message.role == .user && previous?.role == .user
            && previous?.burstGroupID != nil && previous?.burstGroupID == message.burstGroupID
        let joinsBelow = message.role == .user && next?.role == .user
            && next?.burstGroupID != nil && next?.burstGroupID == message.burstGroupID
        let top: CGFloat = isFirst ? 0 : (joinsAbove ? 2 : (compact ? 10 : 14))

        if message.role == .user {
            userRow(message, joinsAbove: joinsAbove, joinsBelow: joinsBelow, isLast: isLast)
                .padding(.top, top)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .scale(scale: 0.92, anchor: .bottomTrailing).combined(with: .opacity),
                            removal: .opacity
                        )
                )
        } else {
            chiefRow(message)
                .padding(.top, top)
                .transition(.opacity)
        }
    }

    private func userRow(_ message: LabMessage, joinsAbove: Bool, joinsBelow: Bool, isLast: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 0) {
                Spacer(minLength: compact ? 28 : 120)
                LabBubble(text: message.text, role: .user, compact: compact, joinsAbove: joinsAbove, joinsBelow: joinsBelow)
            }
            if !joinsBelow {
                if style == .liveCaption, isLast, store.isLive {
                    LiveCaptionView(store: store, compact: compact)
                        .transition(.opacity)
                } else if let delivery = message.deliveryState {
                    LabDeliveryReceipt(state: delivery, compact: compact)
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private func chiefRow(_ message: LabMessage) -> some View {
        if let trace = message.completedTrace {
            switch style {
            case .liveCaption:
                VStack(alignment: .leading, spacing: 3) {
                    chiefBubble(message)
                    LiveCaptionReceipt(trace: trace, store: store, compact: compact)
                }
            case .glassOrb:
                VStack(alignment: .leading, spacing: 6) {
                    GlassOrbReceipt(trace: trace, store: store, compact: compact, namespace: morph)
                    chiefBubble(message)
                }
            case .marginRail:
                MarginRailBeside(trace: trace, store: store) {
                    chiefBubble(message)
                }
            case .bubbleShelf:
                BubbleShelfCompleted(message: message, trace: trace, store: store, compact: compact, namespace: morph)
            case .composerDock:
                VStack(alignment: .leading, spacing: 3) {
                    chiefBubble(message)
                    ComposerDockInspectLink(trace: trace, store: store, compact: compact)
                }
            }
        } else if style == .marginRail {
            HStack(alignment: .top, spacing: 6) {
                Color.clear.frame(width: marginRailGutter, height: 1)
                chiefBubble(message)
            }
        } else {
            chiefBubble(message)
        }
    }

    private func chiefBubble(_ message: LabMessage) -> some View {
        HStack(spacing: 0) {
            LabBubble(text: message.text, role: .chief, compact: compact)
            Spacer(minLength: compact ? 12 : 80)
        }
    }

    // MARK: - Live slot (where Chief's reply will land)

    @ViewBuilder
    private var liveSlot: some View {
        if store.isLive {
            switch style {
            case .glassOrb:
                GlassOrbLive(store: store, compact: compact, namespace: morph)
                    .padding(.top, compact ? 10 : 14)
                    .transition(.opacity)
            case .marginRail:
                MarginRailLive(store: store, compact: compact)
                    .padding(.top, compact ? 10 : 14)
                    .transition(.opacity)
            case .bubbleShelf:
                BubbleShelfLive(store: store, compact: compact, namespace: morph)
                    .padding(.top, compact ? 10 : 14)
                    .transition(.opacity)
            case .liveCaption, .composerDock:
                // The caption sits under the person's bubble; the dock floats over the pane's bottom.
                EmptyView()
            }
        }
    }
}
