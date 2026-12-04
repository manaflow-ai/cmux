#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// How many rows arrived at the end of a subagent's transcript while the reader was away from it
/// (the "↓ N new" pill): the newest rows when they left are remembered, and the rows after them are
/// counted. Back on the end, the count clears. A tool call that joins the run before it keeps its
/// run's row (a group keeps its first call's id), and a row that streams more text is the same row,
/// so neither counts. A row replaced in place keeps its place too: a running call that ends as an
/// edit (`c-X` becomes `e-X`) is the same call, and a newest row that is gone some other way is
/// found by the rows the reader saw before it (#72315: the count froze once its id changed).
struct SubagentUnseen: Equatable {
    /// How many of the newest rows seen are remembered, newest last.
    static let remembered = 4
    /// The newest rows when the reader left the end, newest last, by ``key(_:)`` (empty: on it).
    private(set) var seen: [String] = []
    /// Rows after the newest seen.
    private(set) var count = 0

    /// The newest row when the reader left the end (nil: on it).
    var lastSeen: String? { seen.last }

    /// A row's id as a place in the transcript: a call's row is the call's, whether it shows as a
    /// call (`c-`) or, once it ends, as an edit (`e-`).
    static func key(_ id: String) -> String {
        id.hasPrefix("e-") ? "c-" + id.dropFirst(2) : id
    }

    /// The transcript's rows now, and whether the reader is on the end. True when the count changed.
    @discardableResult
    mutating func update(rows: [TurnRow], following: Bool) -> Bool {
        let was = count
        if following {
            seen = []
            count = 0
        } else if !seen.isEmpty {
            // From the end: only the rows that arrived are looked at. The newest row seen, else the
            // newest one before it still there (k rows before it); none there (they left the
            // window) keeps the count as it was.
            for (k, id) in seen.reversed().enumerated() {
                guard let at = rows.lastIndex(where: { Self.key($0.id) == id }) else { continue }
                // The k seen rows after it are gone: the rows now in their places (at most k, as
                // many as there are) stand for them. Fewer than k there means some were removed (a
                // removed answer merges the call runs around it), not replaced.
                let newest = min(at + k, rows.count - 1)
                count = rows.count - 1 - newest
                // Count from the row now in the newest seen's place on, so the next update finds it:
                // re-keyed now, a row that arrives after a removal is past it and counts.
                if k > 0 {
                    seen = Array(rows[max(0, newest + 1 - Self.remembered)...newest].map { Self.key($0.id) })
                }
                break
            }
        } else {
            seen = rows.suffix(Self.remembered).map { Self.key($0.id) }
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
