import Foundation

/// ``AgentPaneHostError``'s retry class and a failed handshake's `error.details`.
nonisolated extension AgentPaneHostError {
    /// Whether the page's own retries can outlast this failure, so the pane shows nothing while it lasts.
    var isTransient: Bool {
        switch self {
        case .engineStarting, .timedOut: true
        case .engineMissing, .engineFailed: false
        }
    }

    /// The failed handshake's `error.details` (nil: none) for `error`: the host's own error, a host's
    /// refusal (``AgentPaneHostRefusal``), or another.
    static func failureDetails(for error: any Error) -> [String: Any]? {
        if let refusal = error as? any AgentPaneHostRefusal {
            var details: [String: Any] = ["message": refusal.userMessage]
            if let machine = refusal.machineName { details["machineName"] = machine }
            return details
        }
        guard let hostError = error as? AgentPaneHostError else { return nil }
        return hostError.isTransient ? ["reconnecting": true] : nil
    }
}
