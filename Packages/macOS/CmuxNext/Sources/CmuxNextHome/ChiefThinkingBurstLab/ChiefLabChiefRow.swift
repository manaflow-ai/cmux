import SwiftUI

/// Chief's reply with the direction's preserved receipt: a tapback chip, a summary pill, a total
/// line, an absorbed line or a corner badge. Each opens the floating inspector.
struct LabChiefRow: View {
    let store: ChiefThinkingBurstLabStore
    let direction: LabDirection
    let message: LabMessage
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch direction {
            case .headerIsland:
                bubbleRow
                if let trace = message.completedTrace {
                    LabIslandCallsChip(store: store, trace: trace)
                        .padding(.leading, 9)
                        .padding(.top, -6)
                }
            case .glassDeck:
                if let trace = message.completedTrace {
                    LabDeckSummaryPill(store: store, trace: trace)
                        .padding(.bottom, 5)
                }
                bubbleRow
            case .receiptLedger:
                if let trace = message.completedTrace {
                    LabLedgerTotalLine(store: store, trace: trace, compact: compact)
                        .padding(.bottom, 6)
                }
                bubbleRow
            case .thoughtStream:
                if let trace = message.completedTrace {
                    LabStreamSummaryLine(store: store, trace: trace, compact: compact)
                        .padding(.bottom, 5)
                }
                bubbleRow
            case .whisperBadge:
                HStack(alignment: .bottom, spacing: 5) {
                    LabBubble(text: message.text, role: .chief, compact: compact)
                    if let trace = message.completedTrace {
                        LabWhisperBadge(store: store, trace: trace, isLive: false, compact: compact)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var bubbleRow: some View {
        HStack(spacing: 0) {
            LabBubble(text: message.text, role: .chief, compact: compact)
            Spacer(minLength: compact ? 18 : 110)
        }
    }
}
