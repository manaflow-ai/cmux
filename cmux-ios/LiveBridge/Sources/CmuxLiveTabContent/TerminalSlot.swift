import CmuxMobileTerminal
import Observation
import SwiftUI

/// The terminal a tab's page and card show now.
///
/// A tab's first terminal can be a stand-in (its Mac has not listed the tab yet); when the Mac's
/// session exists, the stand-in is replaced here, and the page already on screen swaps to the
/// live terminal without being reopened.
@MainActor
@Observable
final class TerminalSlot {
    var host: TerminalTabHost

    init(host: TerminalTabHost) {
        self.host = host
    }
}

/// A terminal tab's live page: the existing terminal page (the renderer, its key bar above the
/// keyboard and its composer row), for whichever terminal the slot holds.
struct TerminalSlotPage: View {
    let slot: TerminalSlot
    /// The status bar and toolbar at the top, the home indicator at the bottom.
    let insets: EdgeInsets
    /// The page is settled full screen and takes input.
    let isInteractive: Bool
    /// The tab's shell ended on the Mac.
    let shellEnded: Bool

    var body: some View {
        TerminalTabPage(host: slot.host, insets: insets, isInteractive: isInteractive)
            .id(ObjectIdentifier(slot.host))
            .overlay {
                if shellEnded { ShellEndedNote() }
            }
    }
}

/// A terminal tab's card: the existing terminal card (the page's last frame with its newest rows
/// at the card's bottom edge, the Mac's screen as text, or the labeled prompt).
struct TerminalSlotCard: View {
    let slot: TerminalSlot

    /// The insets every terminal card is drawn with in the current app: the status bar at the
    /// top, and at the bottom the band its still ends above. They are fixed, not the chrome's
    /// insets of the moment, so a card looks the same whichever page was last laid out.
    static let insets = EdgeInsets(top: 62, leading: 0, bottom: 98, trailing: 0)

    var body: some View {
        TerminalTabCard(model: slot.host.model, insets: Self.insets)
            .id(ObjectIdentifier(slot.host))
    }
}

/// Over a terminal whose shell ended on the Mac: the Mac's own words for it.
private struct ShellEndedNote: View {
    var body: some View {
        Text("The shell ended.")
            .font(.headline)
            .padding(20)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
            .accessibilityIdentifier("terminal.shellEnded")
    }
}
