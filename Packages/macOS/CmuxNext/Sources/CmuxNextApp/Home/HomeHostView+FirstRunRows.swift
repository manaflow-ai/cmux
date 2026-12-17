import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextHome
import CmuxNextImportCards

extension HomeHostView {
    /// The first-run panel's action rows: start an agent and open a terminal run the same registry actions as the
    /// sidebar's New Agent Chat and New Terminal Tab (and show their shortcuts); Import workspaces from cmux Classic
    /// runs `workspace.importClassic`, its preview first, and shows while classic left workspaces not here yet, so
    /// an upgrade never lands on an empty Home without the way back to them.
    func wireFirstRunRows(_ registry: ActionRegistry) {
        transcript.onFirstRunAction = { action in
            let id: ActionID = switch action {
            case .openTerminal: Self.openTerminalAction
            case .startAgent: Self.startAgentAction
            case .importClassic: Self.importClassicAction
            }
            _ = registry.perform(id, invocation: ActionInvocation(origin: .user))
        }
        classicOfferWatch?.cancel()
        // task-owner: lives as long as this view (cancelled in its deinit); event-driven (Observation of the import scan).
        classicOfferWatch = Task { [weak self] in
            for await offers in ObservationStream({ ImportSuggestionsCenter.shared.offersClassicWorkspaces }) {
                guard let self else { return }
                HomeFirstRunClassicOffer.set(offers, in: transcript)
            }
        }
    }

    static let importClassicAction: ActionID = "workspace.importClassic"
}
