import CmuxDesignSystem
import SwiftUI

/// The compose button was tapped: the new Chief shows at once, as a row with a spinner, until the
/// repository answers with it.
struct ChiefCreatingRow: View {
    var body: some View {
        HStack(spacing: 0) {
            ChiefListRow(
                title: String(localized: "Chief"), subtitle: String(localized: "Cloud"),
                preview: String(localized: "Creating…"), stamp: "", avatar: "C"
            )
            Spinner(size: 14)
        }
        .padding(.trailing, Spacing.l)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("home.chief.creating")
    }
}

/// A refused create, said at the top of the list.
struct ChiefsErrorLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Typeface.meta)
            .foregroundStyle(Palette.danger)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Spacing.l)
            .padding(.bottom, Spacing.s)
            .accessibilityIdentifier("home.chief.changeError")
    }
}

/// "No Conversations", or "No Results" for a search: one quiet line, 120 pt under the bar.
struct ChiefsEmptyNote: View {
    let isSearch: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text(isSearch ? "No Results" : "No Conversations")
                .font(ChiefsTypeface.emptyNote)
                .foregroundStyle(Palette.label2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 120)
                .accessibilityIdentifier("home.empty")
            Spacer(minLength: 0)
        }
    }
}

/// Show Hidden Conversations: what Delete Conversation from List hid lists again.
struct ChiefsShowHiddenButton: View {
    let count: Int
    let action: @MainActor () -> Void

    var body: some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Text(count == 1 ? String(localized: "Show 1 Hidden Conversation") : String(localized: "Show \(count) Hidden Conversations"))
                .font(ChiefsTypeface.listAction)
                .foregroundStyle(Palette.accent)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(ChiefPressFillStyle())
        .padding(.vertical, Spacing.s)
        .accessibilityIdentifier("home.showHidden")
    }
}

/// The toast over the rows when a refresh failed: the rows kept are older than the reader asked
/// for. It takes its own room under the bar and covers no row.
struct ChiefsRefreshBanner: View {
    let isShown: Bool
    let retry: @MainActor () -> Void

    var body: some View {
        ZStack {
            if isShown {
                HStack(spacing: Spacing.s) {
                    Image(systemName: "exclamationmark.triangle")
                        .accessibilityHidden(true)
                    Text("Couldn't refresh").lineLimit(1)
                    Text(verbatim: "·").accessibilityHidden(true)
                    Button("Retry") {
                        Haptics.send()
                        retry()
                    }
                    .buttonStyle(ChiefPressFillStyle())
                    .accessibilityIdentifier("connection.retry")
                }
                .font(Typeface.meta.weight(.semibold))
                .foregroundStyle(Palette.label)
                // A banner over the list: readable, never a wall of text.
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
                .padding(.horizontal, Spacing.l)
                .padding(.vertical, Spacing.s)
                .transition(.opacity.combined(with: .offset(y: -12)))
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity)
        .motion(Motion.snappy, value: isShown)
    }
}
