import Foundation

/// Why cmux did not start or reach a pane's helper, as the pane says it (PROTOCOL.md, "Which helpers cmux shows").
public nonisolated enum RemoteLayerHelperBlock: Equatable, Sendable {
    /// Code the person has not added. The pane offers Add, which asks them on cmux's approval card.
    case notAdded(RemoteLayerHelperSigner)
    /// No valid code signature: nothing to add.
    case notSigned(String)

    /// The launcher's refusal as a block; nil for any other failure (a crash, a missing file).
    init?(_ error: any Error) {
        guard let failure = error as? RemoteLayerHelperLauncher.Failure else { return nil }
        switch failure {
        case .notAdded(let signer): self = .notAdded(signer)
        case .notSigned(let problem): self = .notSigned(problem.description)
        default: return nil
        }
    }

    /// The code the person would add, when there is any.
    public var signer: RemoteLayerHelperSigner? {
        switch self {
        case .notAdded(let signer): signer
        case .notSigned: nil
        }
    }

    /// `remoteLayer.state`'s word for it.
    var code: String {
        switch self {
        case .notAdded: "not_added"
        case .notSigned: "not_signed"
        }
    }
}
