#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// How many rows arrived at the end of a subagent's transcript while the reader was away from it
/// (the "↓ N new" pill): the newest row when they left is remembered, and the rows after it are
/// counted. Back on the end, the count clears. A tool call that joins the run before it keeps its
/// run's row (a group keeps its first call's id), and a row that streams more text is the same row,
/// so neither counts.
struct SubagentUnseen: Equatable {
    /// The newest row when the reader left the end (nil: on it).
    private(set) var lastSeen: String?
    /// Rows after `lastSeen`.
    private(set) var count = 0

    /// The transcript's rows now, and whether the reader is on the end. True when the count changed.
    @discardableResult
    mutating func update(rows: [TurnRow], following: Bool) -> Bool {
        let was = count
        if following {
            lastSeen = nil
            count = 0
        } else if let lastSeen {
            // From the end: only the rows that arrived are looked at. A row that is gone (it left the
            // window) keeps the count as it was.
            if let at = rows.lastIndex(where: { $0.id == lastSeen }) { count = rows.count - 1 - at }
        } else {
            lastSeen = rows.last?.id
            count = 0
        }
        return count != was
    }
}

/// The pill's state, shared by the transcript host (which counts and jumps) and the screen (which
/// draws the pill).
@MainActor @Observable
final class SubagentNewRows {
    /// Rows that arrived below the reader (0: no pill).
    var count = 0
    /// Jumps to the end and follows it again (the host's).
    @ObservationIgnored var jump: (@MainActor () -> Void)?

    init() {}
}

/// "↓ N new" at the bottom of a running subagent's transcript while the reader is away from its end:
/// the Feed's new-events pill (glass capsule, 36 pt), pointing down. A tap jumps to the end.
struct SubagentNewRowsPill: View {
    let model: SubagentNewRows

    var body: some View {
        let count = model.count
        ZStack {
            if count > 0 {
                Button {
                    model.jump?()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down")
                        Text("\(count) new")
                            .contentTransition(.numericText())
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.leading, 12)
                    .padding(.trailing, 14)
                    .frame(height: 36)
                    // The whole capsule takes the tap, not only its text (the Feed pill's lesson).
                    .contentShape(.capsule)
                }
                .buttonStyle(.cmuxPressGlass)
                .glassEffect(.regular.interactive(), in: .capsule)
                .accessibilityLabel("\(count) new items")
                .accessibilityHint("Jumps to the end")
                .accessibilityIdentifier("chat.subagent.newRows")
                .transition(.offset(y: 12).combined(with: .opacity))
            }
        }
        .padding(.bottom, 12)
        .animation(.cmuxMobileSnap.unlessReduceMotion, value: count > 0)
        .animation(.cmuxMobileSnap.unlessReduceMotion, value: count)
    }
}
#endif
