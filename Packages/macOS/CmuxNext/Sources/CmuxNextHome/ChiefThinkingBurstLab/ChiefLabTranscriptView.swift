import SwiftUI

/// One pane's transcript: the same messages in every direction, stacked from the top, with the
/// direction's own live area under the newest bubble and its own receipt on each Chief reply.
struct LabTranscriptPane: View {
    let store: ChiefThinkingBurstLabStore
    let direction: LabDirection
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var bottomID: String { "lab-bottom-\(direction.rawValue)" }

    var body: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    // Top-anchored: the first message sits under the header, never pushed down by a void.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(store.clusters) { cluster in
                            LabClusterRow(store: store, direction: direction, cluster: cluster, compact: compact)
                                .padding(.top, compact ? 10 : 12)
                                .transition(cluster.role == .user ? .labSend : .labReply)
                        }
                        LabLiveArea(store: store, direction: direction, compact: compact)
                        Color.clear
                            .frame(height: 16)
                            .id(bottomID)
                    }
                    .padding(.top, 42)
                    .padding(.horizontal, compact ? 10 : 22)
                    .frame(maxWidth: compact ? .infinity : 680, alignment: .topLeading)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .onChange(of: store.scrollVersion) { _, _ in
                    if reduceMotion {
                        proxy.scrollTo(bottomID, anchor: .bottom)
                    } else {
                        withAnimation(LabMotion.snap) { proxy.scrollTo(bottomID, anchor: .bottom) }
                    }
                }
                .onAppear {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            }

            // The capsule sits on a band of the canvas: a scrolled bubble goes under the band's
            // edge, never under the capsule's text.
            LabChiefHeader(store: store, direction: direction)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity)
                .background(LabPalette.canvas(for: colorScheme))
        }
    }
}

struct LabClusterRow: View {
    let store: ChiefThinkingBurstLabStore
    let direction: LabDirection
    let cluster: LabCluster
    let compact: Bool

    var body: some View {
        if cluster.role == .user {
            LabUserCluster(direction: direction, cluster: cluster, compact: compact)
        } else {
            LabChiefRow(store: store, direction: direction, message: cluster.messages[0], compact: compact)
        }
    }
}

/// The direction's live area, under the newest bubble while Chief holds or works. The header
/// island draws nothing here: its activity is in the header.
struct LabLiveArea: View {
    let store: ChiefThinkingBurstLabStore
    let direction: LabDirection
    let compact: Bool

    var body: some View {
        if let trace = store.activeTrace, direction != .headerIsland {
            Group {
                switch direction {
                case .headerIsland:
                    EmptyView()
                case .glassDeck:
                    LabGlassDeck(store: store, trace: trace, compact: compact)
                case .receiptLedger:
                    LabReceiptLedger(store: store, trace: trace, compact: compact)
                case .thoughtStream:
                    LabThoughtStream(store: store, trace: trace, compact: compact)
                case .whisperBadge:
                    LabWhisperLive(store: store, trace: trace, compact: compact)
                }
            }
            .padding(.top, compact ? 10 : 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.labLive)
        }
    }
}
