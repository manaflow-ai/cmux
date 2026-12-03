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
    /// The tab's shell ended on the Mac: what the page says over the terminal. Nil: it runs.
    let ended: ShellEnded?

    var body: some View {
        TerminalTabPage(host: slot.host, insets: insets, isInteractive: isInteractive)
            .id(ObjectIdentifier(slot.host))
            .overlay {
                if let ended { ShellEndedNote(ended: ended) }
            }
    }
}

/// A terminal tab whose shell ended on its Mac, which keeps the tab.
struct ShellEnded {
    /// The Mac lets this phone change the workspace's tabs.
    let canRestart: Bool
    /// Asks the Mac to start the tab's shell again.
    let restart: @MainActor () -> Void

    /// The Mac's wording of the action (its button and its tab menu row).
    static let restartTitle = "Restart Shell Here"
    static let restartSymbol = "arrow.counterclockwise"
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

/// Over a terminal whose shell ended on the Mac: the Mac's own words for it, and its button that
/// starts the shell again.
private struct ShellEndedNote: View {
    let ended: ShellEnded

    var body: some View {
        VStack(spacing: 12) {
            Text("The shell ended.").font(.headline)
            Button(ShellEnded.restartTitle, systemImage: ShellEnded.restartSymbol) { ended.restart() }
                .buttonStyle(.borderedProminent)
                .disabled(!ended.canRestart)
        }
        .padding(20)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .accessibilityIdentifier("terminal.shellEnded")
    }
}
