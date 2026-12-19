#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileWorkspaces
extension MacFileFailure {
    /// The link's file reader's reason, as a browser tab's card words it.
    init(_ reason: ArtifactUnavailable.Reason, message: String) {
        switch reason {
        case .missing: self = .missing
        case .unreadable: self = .unreadable
        case .offline: self = .offline
        case .macOutdated: self = .macOutdated
        case .stalled: self = .stalled
        case .notText: self = .notText
        case .other: self = .other(message)
        }
    }
}
#endif
