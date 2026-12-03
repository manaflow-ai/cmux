import CmuxDomain
import CmuxMobileChief
import CmuxMobileModel
import CmuxMobileTransport

// The new app's value types and the old data plane's share several names. Inside the bridge the
// plain name is always the new app's (CmuxDomain); the old one is spelled `Old…`.
typealias Team = CmuxDomain.Team
typealias Workspace = CmuxDomain.Workspace
typealias WorkspaceTab = CmuxDomain.WorkspaceTab
typealias SignInMethod = CmuxDomain.SignInMethod
typealias UserFacingError = CmuxDomain.UserFacingError
typealias MacLink = CmuxDomain.MacLink
typealias ChiefTurnFailure = CmuxDomain.ChiefTurnFailure

typealias OldTeam = CmuxMobileModel.Team
typealias OldWorkspace = CmuxMobileModel.Workspace
typealias OldWorkspaceTab = CmuxMobileModel.WorkspaceTab
typealias OldTurnFailure = CmuxMobileChief.ChiefTurnFailure
/// The old layer's own rule for turning an error into a sentence a person may read.
typealias OldErrorWords = CmuxMobileModel.UserFacingError
