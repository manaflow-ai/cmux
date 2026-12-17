import AppKit

/// Home's first-run Import workspaces from cmux Classic row (`HomeFirstRunView.classic`): the host shows it while
/// classic left workspaces that are not here yet, so an upgrade never lands on an empty Home without the way back.
public enum HomeFirstRunClassicOffer {
    /// Shows or removes the row on `view`'s first-run panel; the same answer again changes nothing.
    @MainActor public static func set(_ offers: Bool, in view: HomeNativeTranscriptView) {
        view.firstRun.setOffersClassic(offers)
    }
}
