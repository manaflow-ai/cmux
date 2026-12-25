import MessagesLabHome
import SwiftUI

/// Root SwiftUI view for the Chief Thinking & Burst Lab window.
/// Defaults to **All 5 Side-by-Side** so all five Liquid Glass thinking + tool-call
/// prototypes react in exact lockstep to the shared composer and burst modes; includes a
/// `Side-by-Side | Single` toggle to zoom into any individual prototype.
struct ChiefThinkingBurstLabView: View {
    let store: ChiefThinkingBurstLabStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            controlBar
            Divider()
                .overlay(LabPalette.hairlineBorder(for: colorScheme))

            if store.layoutMode == .sideBySide {
                sideBySideComparisonStage
            } else {
                singlePrototypeStage
            }

            Divider()
                .overlay(LabPalette.hairlineBorder(for: colorScheme))
            sharedComposerDock
        }
        .background(LabPalette.windowCanvas(for: colorScheme))
    }

    // MARK: - Top Control Bar

    private var controlBar: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                layoutModePicker

                if store.layoutMode == .single {
                    stylePicker
                } else {
                    Text("All 5 prototypes synchronized · click any column title to sync Live Chief or zoom in")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                Text("⌃⌥1–5")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                appearancePicker
            }

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Text("Burst")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    burstModePicker
                }

                Text(store.burstMode.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                Button {
                    store.runFourMessageBurstDemo()
                } label: {
                    Text("Run 4-Message Burst")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(LabPalette.iMessageBlue)
                        )
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()

                Button {
                    store.runMultiToolTurnDemo()
                } label: {
                    Text("Run Multi-Tool Turn")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(LabPalette.subtleSurface(for: colorScheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(LabPalette.hairlineBorder(for: colorScheme), lineWidth: 0.5)
                        )
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()

                Button {
                    store.reset()
                } label: {
                    Text("Reset")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(LabPalette.topBarBackground(for: colorScheme))
    }

    private var layoutModePicker: some View {
        HStack(spacing: 2) {
            ForEach(LabLayoutMode.allCases) { mode in
                let selected = store.layoutMode == mode
                Button {
                    store.layoutMode = mode
                } label: {
                    Text(mode.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(selected ? (colorScheme == .dark ? Color.white.opacity(0.15) : Color.white) : Color.clear)
                        )
                        .shadow(color: selected && colorScheme == .light ? Color.black.opacity(0.06) : .clear, radius: 1, y: 0.5)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(LabPalette.subtleSurface(for: colorScheme))
        )
    }

    private var stylePicker: some View {
        HStack(spacing: 2) {
            ForEach(HomeThinkingPresentationStyle.allCases) { style in
                let selected = store.selectedStyle == style
                Button {
                    store.selectStyle(style)
                } label: {
                    Text(style.shortTitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(selected ? (colorScheme == .dark ? Color.white.opacity(0.15) : Color.white) : Color.clear)
                        )
                        .shadow(color: selected && colorScheme == .light ? Color.black.opacity(0.06) : .clear, radius: 1, y: 0.5)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(LabPalette.subtleSurface(for: colorScheme))
        )
    }

    private var burstModePicker: some View {
        HStack(spacing: 2) {
            ForEach(LabBurstMode.allCases) { mode in
                let selected = store.burstMode == mode
                Button {
                    store.burstMode = mode
                } label: {
                    Text(mode.shortTitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(selected ? (colorScheme == .dark ? Color.white.opacity(0.15) : Color.white) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(mode.summary)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(LabPalette.subtleSurface(for: colorScheme))
        )
    }

    private var appearancePicker: some View {
        HStack(spacing: 2) {
            ForEach(LabAppearanceMode.allCases) { mode in
                let selected = store.appearanceMode == mode
                Button {
                    store.appearanceMode = mode
                } label: {
                    Text(mode.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(selected ? (colorScheme == .dark ? Color.white.opacity(0.15) : Color.white) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(LabPalette.subtleSurface(for: colorScheme))
        )
    }

    // MARK: - Default Layout: All 5 Side-by-Side Synchronized Panes

    private var sideBySideComparisonStage: some View {
        GeometryReader { geo in
            let horizontalPadding: CGFloat = 12
            let columnSpacing: CGFloat = 8
            let availableWidth = geo.size.width - (horizontalPadding * 2) - (columnSpacing * 4)
            let columnWidth = max(284, availableWidth / 5.0)
            let needsHorizontalScroll = (columnWidth * 5.0 + columnSpacing * 4 + horizontalPadding * 2) > geo.size.width + 1

            ScrollView(.horizontal, showsIndicators: needsHorizontalScroll) {
                HStack(alignment: .top, spacing: columnSpacing) {
                    ForEach(HomeThinkingPresentationStyle.allCases) { style in
                        ChiefPrototypeColumnCard(
                            store: store,
                            style: style,
                            isSelectedForLive: store.selectedStyle == style,
                            onSelectForLive: { store.selectStyle(style) },
                            onZoomSingle: {
                                store.selectStyle(style)
                                store.layoutMode = .single
                            }
                        )
                        .frame(width: columnWidth, height: max(260, geo.size.height - 20))
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Single Prototype Focus Layout

    private var singlePrototypeStage: some View {
        VStack(spacing: 0) {
            HStack {
                Text(store.selectedStyle.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Text("Synced to Live Chief")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 7)

            ChiefTranscriptPane(
                store: store,
                style: store.selectedStyle,
                compact: false,
                maxContentWidth: 740
            )
        }
    }

    // MARK: - One Shared Zero-Latency Composer Dock Driving All Panes in Lockstep

    private var sharedComposerDock: some View {
        HStack {
            Spacer(minLength: 0)
            ChiefBurstComposerView(store: store)
                .frame(maxWidth: 780)
            Spacer(minLength: 0)
        }
        .background(LabPalette.topBarBackground(for: colorScheme).opacity(0.6))
    }
}

// MARK: - One Synchronized Column Card in Side-by-Side Mode

private struct ChiefPrototypeColumnCard: View {
    let store: ChiefThinkingBurstLabStore
    let style: HomeThinkingPresentationStyle
    let isSelectedForLive: Bool
    let onSelectForLive: () -> Void
    let onZoomSingle: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            // Column header: style title + Live sync indicator + Zoom to Single button
            HStack(spacing: 6) {
                Button(action: onSelectForLive) {
                    HStack(spacing: 5) {
                        Text(style.shortTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isSelectedForLive {
                            Text("Live")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(LabPalette.subtleSurface(for: colorScheme))
                                )
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("Apply \(style.title) to Chief’s live Home transcript")

                Spacer(minLength: 4)

                Button(action: onZoomSingle) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()
                .accessibilityLabel("Zoom into \(style.shortTitle)")
                .help("Focus \(style.shortTitle) in Single view")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(LabPalette.topBarBackground(for: colorScheme).opacity(0.75))

            Divider()
                .overlay(LabPalette.hairlineBorder(for: colorScheme))

            ChiefTranscriptPane(
                store: store,
                style: style,
                compact: true,
                maxContentWidth: nil
            )
        }
        .background(LabPalette.windowCanvas(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isSelectedForLive
                        ? (colorScheme == .dark ? Color.white.opacity(0.26) : Color.black.opacity(0.20))
                        : LabPalette.hairlineBorder(for: colorScheme),
                    lineWidth: isSelectedForLive ? 1 : 0.5
                )
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Reusable Synchronized Transcript Stream (used in both Side-by-Side columns and Single view)

private struct ChiefTranscriptPane: View {
    let store: ChiefThinkingBurstLabStore
    let style: HomeThinkingPresentationStyle
    let compact: Bool
    let maxContentWidth: CGFloat?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var bottomAnchorID: String {
        "chief-bottom-anchor-\(style.rawValue)"
    }

    var body: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: compact ? 44 : 54)

                        ForEach(Array(store.messages.enumerated()), id: \.element.id) { index, message in
                            let prev = index > 0 ? store.messages[index - 1] : nil
                            let next = index + 1 < store.messages.count ? store.messages[index + 1] : nil
                            let isBurstContinuation = prev?.role == .user && message.role == .user
                                && prev?.burstGroupID != nil && prev?.burstGroupID == message.burstGroupID
                            let isLastInBurst = next?.role != .user || next?.burstGroupID != message.burstGroupID

                            messageRow(
                                message,
                                topSpacing: index == 0 ? 4 : (isBurstContinuation ? 2 : (compact ? 10 : 12)),
                                showDeliveryReceipt: message.role == .user && (isLastInBurst || message.deliveryState == .foldedIntoReply || message.deliveryState == .triggeredReplan)
                            )
                            .id("\(style.rawValue)-\(message.id.uuidString)")
                        }

                        ChiefLiveThinkingArea(store: store, style: style, compact: compact)
                            .padding(.top, compact ? 10 : 12)
                            .id("chief-live-\(style.rawValue)")

                        Color.clear
                            .frame(height: 12)
                            .id(bottomAnchorID)
                    }
                    .padding(.horizontal, compact ? 10 : 24)
                    .frame(maxWidth: maxContentWidth ?? .infinity)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: store.scrollVersion) { _, _ in
                    if reduceMotion {
                        proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                        }
                    }
                }
                .onAppear {
                    proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                }
            }

            ChiefLabHeaderView(store: store, style: style, compact: compact)
        }
    }

    @ViewBuilder
    private func messageRow(_ message: LabMessage, topSpacing: CGFloat, showDeliveryReceipt: Bool) -> some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 3.5) {
            if message.role == .chief, let trace = message.completedTrace, style != .headerDynamicLens {
                ChiefCompletedReceiptView(trace: trace, style: style, store: store, compact: compact)
            }

            HStack {
                if message.role == .user { Spacer(minLength: compact ? 24 : 80) }

                Text(message.text)
                    .font(.system(size: compact ? 12.5 : 13.5))
                    .lineSpacing(compact ? 1.5 : 2)
                    .foregroundStyle(message.role == .user ? .white : .primary)
                    .textSelection(.enabled)
                    .padding(.horizontal, compact ? 10.5 : 13)
                    .padding(.vertical, compact ? 7 : 8.5)
                    .background(
                        RoundedRectangle(cornerRadius: compact ? 15 : 17, style: .continuous)
                            .fill(message.role == .user ? LabPalette.iMessageBlue : LabPalette.incomingBubbleFill(for: colorScheme))
                    )

                if message.role == .chief { Spacer(minLength: compact ? 16 : 80) }
            }

            if message.role == .chief, let trace = message.completedTrace, style == .headerDynamicLens {
                ChiefCompletedReceiptView(trace: trace, style: .headerDynamicLens, store: store, compact: compact)
            }

            if showDeliveryReceipt, let delivery = message.deliveryState {
                Text(delivery.label)
                    .font(.system(size: compact ? 10 : 10.5, weight: .medium))
                    .foregroundStyle(delivery == .foldedIntoReply || delivery == .triggeredReplan ? .secondary : .tertiary)
                    .padding(.trailing, 3)
            }
        }
        .padding(.top, topSpacing)
    }
}
