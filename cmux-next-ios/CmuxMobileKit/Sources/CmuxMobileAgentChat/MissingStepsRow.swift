import CmuxSpinner
import SwiftUI

/// Where an opened fold's records that are not read yet go (``AgentTurn/missingSteps``): a
/// spinner and "Loading earlier steps…", at the top of the fold, under the prompt. Drawn, it asks
/// the chat's source for them (``AgentChatStore/loadMissingSteps(turnID:)``), whatever the
/// read-ahead's pace: the reader is waiting on it. What lands goes in under it, above the rows
/// the reader sees, and the row moves up with the turn's start; it goes once the turn is whole.
///
/// Aziz, 2026-12-18: "im not a big fan of obscuring stuff in the collapsed Worked for > because if
/// it's unfinished when revealed itll look weird": a turn never opens looking whole without them.
struct MissingStepsRow: View {
    let turnID: String
    let missing: MissingSteps
    let store: AgentChatStore

    /// The row's height (the list's estimate is the drawn one, so nothing moves when it is measured).
    static let height: CGFloat = 32

    static var words: String {
        String(localized: "mobile.agentChat.missingSteps.loading", defaultValue: "Loading earlier steps\u{2026}", bundle: .module)
    }

    var body: some View {
        HStack(spacing: 8) {
            CmuxSpinner(size: 16, role: .page)
            Text(Self.words)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.missingSteps")
        // Each time it is drawn for a new part of the turn (the part read moved its edge): asked again.
        .task(id: missing) { store.loadMissingSteps(turnID: turnID) }
    }
}
