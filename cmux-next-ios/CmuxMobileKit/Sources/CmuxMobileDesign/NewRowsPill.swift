#if os(iOS)
import SwiftUI

/// A `.down` list's "N new" pill (``PagedList/pagedNewestIndicator(_:)``): the Feed's new-events
/// pill as a shared piece (an up arrow and the count on a glass capsule, under the list's top edge),
/// for lists whose new rows land above a reader who scrolled away. Shown while the reader is away
/// and rows arrived; a tap takes the list to its newest rows (on the list's spring; at once with
/// Reduce Motion).
public struct NewRowsPill: View {
    let newest: PagedListNewest
    let label: (Int) -> String
    let identifier: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `label`: what VoiceOver says for a count ("3 new chats").
    public init(_ newest: PagedListNewest, identifier: String, label: @escaping (Int) -> String) {
        self.newest = newest
        self.identifier = identifier
        self.label = label
    }

    public var body: some View {
        let count = newest.unseen
        ZStack {
            if newest.isAway, count > 0 {
                Button(action: newest.jump) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up")
                        Text("\(count) new", bundle: .module)
                            .contentTransition(.numericText())
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.leading, 12)
                    .padding(.trailing, 14)
                    .frame(height: 36)
                    // The whole capsule takes the tap, not only its text.
                    .contentShape(.capsule)
                }
                .buttonStyle(.cmuxPressGlass)
                .glassEffect(.regular.interactive(), in: .capsule)
                .accessibilityLabel(label(count))
                .accessibilityIdentifier(identifier)
                .transition(reduceMotion ? .opacity : .offset(y: -12).combined(with: .opacity))
            }
        }
        .padding(.top, 8)
        .animation(reduceMotion ? nil : CmuxMobileTheme.standard.motion.snappy.animation, value: newest.isAway && count > 0)
    }
}
#endif
