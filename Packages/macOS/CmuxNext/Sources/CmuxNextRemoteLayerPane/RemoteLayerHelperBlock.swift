import Foundation

/// Why cmux did not start or reach a pane's helper, as the pane says it (PROTOCOL.md, "Which helpers cmux shows").
public nonisolated enum RemoteLayerHelperBlock: Equatable, Sendable {
    /// Code the person has not added. The pane offers Add, which asks them on cmux's approval card.
    case notAdded(RemoteLayerHelperSigner)
    /// A helper the person added whose code is not sealed (``RemoteLayerCode/sealed``): the card asks them about each
    /// start, and the pane offers Show Once, which asks again.
    case notSealed(RemoteLayerHelperSigner)
    /// No valid code signature: nothing to add.
    case notSigned(String)
    /// The helper cannot start under the current signing policy, even with approval.
    case notAllowedSource

    /// The launcher's refusal as a block; nil for any other failure (a crash, a missing file).
    init?(_ error: any Error) {
        guard let failure = error as? RemoteLayerHelperLauncher.Failure else { return nil }
        switch failure {
        case .notAdded(let signer): self = .notAdded(signer)
        case .notSealed(let signer): self = .notSealed(signer)
        case .notAllowedSource: self = .notAllowedSource
        case .notSigned(let problem): self = .notSigned(problem.description)
        default: return nil
        }
    }

    /// The code the person would add, or show once, when there is any.
    public var signer: RemoteLayerHelperSigner? {
        switch self {
        case .notAdded(let signer), .notSealed(let signer): signer
        case .notSigned, .notAllowedSource: nil
        }
    }

    /// `remoteLayer.state`'s word for it.
    var code: String {
        switch self {
        case .notAdded: "not_added"
        case .notSealed: "not_sealed"
        case .notSigned: "not_signed"
        case .notAllowedSource: "not_allowed_source"
        }
    }
}
