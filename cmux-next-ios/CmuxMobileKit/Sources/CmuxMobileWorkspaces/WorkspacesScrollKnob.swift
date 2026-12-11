#if os(iOS)
import CmuxMobileDesign

/// The Workspaces list's scroll indicator drawn by the app (`WorkspacesIndicatorMode.app`): the
/// shared one (`ListScrollKnob`), placed from `WorkspacesListPlace.geometry` and sending the list
/// to places through `WorkspacesListPlace.seek`.
typealias WorkspacesScrollKnob = ListScrollKnob
#endif
