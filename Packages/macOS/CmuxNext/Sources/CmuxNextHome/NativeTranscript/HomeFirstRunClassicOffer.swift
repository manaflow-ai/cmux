public import AppKit
public import CmuxNextActions
import CmuxNextCompat

/// Home's first-run Import workspaces from cmux Classic row (`HomeFirstRunView.classic`): the host shows it while
/// classic left workspaces that are not here yet, so an upgrade never lands on an empty Home without the way back.
public struct HomeFirstRunClassicOffer {
    public init() {}
    /// Follows `offers` (the import scan's answer) onto `view`'s first-run panel, until the returned task is cancelled.
    /// task-owner: the caller (the Home host view, which cancels it in its deinit); event-driven (Observation).
    @MainActor public static func follow(in view: HomeNativeTranscriptView, offers: @escaping @MainActor @Sendable () -> Bool) -> Task<Void, Never> {
        Task { [weak view] in
            for await shows in ObservationStream(offers) {
                guard let view else { return }
                view.firstRun.setOffersClassic(shows)
            }
        }
    }
}

extension HomeFirstRunAction {
    /// The registry action each first-run row runs: the sidebar's New Terminal Tab and New Agent Chat, and Import
    /// Workspaces from Classic cmux (its preview first).
    public var actionID: ActionID {
        switch self {
        case .openTerminal: "newSurface"
        case .startAgent: "palette.newAgentChat"
        case .importClassic: "workspace.importClassic"
        }
    }
}
