import SwiftUI

/// The find bar's button that loads a mirrored pane's whole tmux history.
struct SurfaceSearchFullHistoryButton: View {
    let search: RemoteTmuxFullHistorySearch

    var body: some View {
        Button(action: {
            Task { @MainActor in await search.load() }
        }) {
            if search.state == .loading {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: Self.symbolName(for: search.state))
            }
        }
        .buttonStyle(SearchButtonStyle())
        .disabled(search.state == .loading)
        .safeHelp(help)
        .accessibilityIdentifier("TerminalFindFullTmuxHistoryButton")
    }

    /// The button's symbol for a load state.
    static func symbolName(for state: RemoteTmuxFullHistorySearch.State) -> String {
        switch state {
        case .notLoaded, .loading: return "clock.arrow.circlepath"
        case .loaded(_, let truncated):
            // A partial load gets its own symbol so it reads as partial without the tooltip.
            return truncated ? "checkmark.circle.trianglebadge.exclamationmark" : "checkmark.circle"
        case .alternateScreen: return "rectangle.slash"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var help: String {
        switch search.state {
        case .notLoaded:
            return String(
                localized: "search.fullTmuxHistory.help",
                defaultValue: "Search full tmux history (Option-Return)"
            )
        case .loading:
            return String(
                localized: "search.fullTmuxHistory.loading.help",
                defaultValue: "Loading tmux history…"
            )
        case .loaded(_, let truncated):
            return truncated
                ? String(
                    localized: "search.fullTmuxHistory.truncated.help",
                    defaultValue: "Loaded the newest part of this pane's tmux history. Click to load it again."
                )
                : String(
                    localized: "search.fullTmuxHistory.loaded.help",
                    defaultValue: "Searching this pane's full tmux history. Click to load it again."
                )
        case .alternateScreen:
            return String(
                localized: "search.fullTmuxHistory.alternateScreen.help",
                defaultValue: "Full tmux history can't be loaded while this pane shows a full-screen app"
            )
        case .failed:
            return String(
                localized: "search.fullTmuxHistory.failed.help",
                defaultValue: "Couldn't load tmux history. Click to try again."
            )
        }
    }
}
