import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Under the chat header: Try Again for a failed turn, or the Mac away.
struct ChiefStatusBar: View {
    let model: ChiefConversationModel
    /// The bar grew, shrank or went away: its UIKit host lays it out again.
    var resized: () -> Void = {}
    /// The bar starts fading out (true) or in (false) over `duration`: the host fades its
    /// backing band with it.
    var fading: (_ out: Bool, _ duration: Double) -> Void = { _, _ in }
    /// The away-Mac bar's Ask Cloud Chief (the screen hands over the composer's text).
    var askCloudChief: () -> Void = {}

    /// What the bar shows. It outlives `model.barItem` by the fade, so the bar leaves before
    /// the conversation moves up into its room.
    @State private var shown: ChiefBarItem?
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let fadeDuration = 0.2

    /// The fade the host's band runs with the bar: none under Reduce Motion, as the bar's own.
    static func bandFadeDuration(reduceMotion: Bool) -> Double { reduceMotion ? 0 : fadeDuration }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .onAppear {
            shown = model.barItem
            visible = shown != nil
            if visible { fading(false, 0) }
        }
        .onChange(of: model.barItem) { _, item in
            if let item {
                let appearing = shown == nil
                shown = item
                guard appearing else { return }
                // Room first, then the bar fades in.
                resized()
                fading(false, Self.bandFadeDuration(reduceMotion: reduceMotion))
                withAnimation(.easeOut(duration: Self.fadeDuration).unlessReduceMotion) { visible = true }
            } else if shown != nil {
                // The bar fades out first; then the room closes.
                fading(true, Self.bandFadeDuration(reduceMotion: reduceMotion))
                withAnimation(.easeIn(duration: Self.fadeDuration).unlessReduceMotion) {
                    visible = false
                } completion: {
                    shown = nil
                    resized()
                }
            }
        }
        .onChange(of: layoutKey) { resized() }
    }

    /// What changes the bar's height: what it shows.
    private var layoutKey: String {
        switch shown {
        case let .failure(id, _)?: id
        case let .macAway(reason)?: "away\u{0}" + reason
        case nil: ""
        }
    }

    @ViewBuilder private var content: some View {
        switch shown {
        case let .failure(_, failure)?: failureBar(failure)
        case let .macAway(reason)?: macAwayBar(reason: reason)
        case nil: EmptyView()
        }
    }

    /// Chief's newest turn failed: the reason in plain words and Try Again, which sends the
    /// message it was answering again (a new turn: only the person chooses it).
    private func failureBar(_ failure: ChiefTurnFailure) -> some View {
        Button { model.retryFailedTurn() } label: {
            ChiefStatusBarLabel(
                symbol: "exclamationmark.bubble.fill", symbolInk: AnyShapeStyle(Palette.chatFailureMark),
                title: ChiefFailureText.barTitle(failure), detail: "Send your last message again."
            ) {
                Text("Try Again").font(Typeface.sectionHeader)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .buttonStyle(.pressFill)
        .padding(.horizontal, 16)
        .accessibilityIdentifier("chief.failure.bar")
        .accessibilityHint("Sends your last message to Chief again")
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
    }

    /// The Mac is away: Chief reads its cloud copy, so what is sent waits for the Mac. Ask Cloud
    /// Chief hands the composer's text (or the newest message) to the Cloud Chief now.
    private func macAwayBar(reason: String) -> some View {
        Button { askCloudChief() } label: {
            ChiefStatusBarLabel(
                symbol: "icloud", symbolInk: AnyShapeStyle(.secondary),
                title: reason, detail: "Messages wait for your Mac."
            ) {
                Text("Ask Cloud Chief").font(Typeface.sectionHeader).foregroundStyle(.tint)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .buttonStyle(.pressFill)
        .padding(.horizontal, 16)
        .accessibilityIdentifier("chief.askCloudChief")
        .accessibilityHint("Sends your message to Cloud Chief with this chat's recent messages")
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
    }
}

/// One bar's card: a mark, two lines and the action's name at the trailing edge.
private struct ChiefStatusBarLabel<Action: View>: View {
    let symbol: String
    let symbolInk: AnyShapeStyle
    let title: String
    let detail: LocalizedStringKey
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(Typeface.body).foregroundStyle(symbolInk)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(Typeface.sectionHeader).lineLimit(2)
                Text(detail).font(Typeface.meta).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            action
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .background(Palette.card, in: .rect(cornerRadius: 20, style: .continuous))
    }
}
