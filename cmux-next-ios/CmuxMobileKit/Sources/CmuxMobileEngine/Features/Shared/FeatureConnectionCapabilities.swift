#if os(iOS)
import Foundation

public enum FeatureSavedConnectionEditResult: Sendable, Equatable {
    case updatedLabel
    case updatedEndpoint
}

@MainActor
public protocol FeatureSavedConnectionEditing: AnyObject {
    @discardableResult
    func editSavedConnection(
        environmentID: String, label: String, endpoint: String
    ) async throws -> FeatureSavedConnectionEditResult
}


#endif
