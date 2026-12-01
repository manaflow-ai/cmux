#if os(iOS)
import Foundation

enum ConnectionHubStatus: Equatable {
    case disabled
    case checking
    case connecting
    case offline
    case online
    case needsPairing

    var title: String {
        switch self {
        case .disabled: "Off"
        case .checking: "Checking"
        case .connecting: "Connecting"
        case .offline: "Offline"
        case .online: "Online"
        case .needsPairing: "Pair again"
        }
    }
}

enum ConnectionHubPresentation {
    static func status(
        for environment: FeatureEnvironment,
        pendingEnabled: Bool? = nil
    ) -> ConnectionHubStatus {
        guard pendingEnabled ?? environment.isEnabled else { return .disabled }

        if pendingEnabled == true && !environment.isEnabled {
            return .connecting
        }

        return switch environment.connectionState {
        case .connected: .online
        case .connecting, .reconnecting: .connecting
        case .disconnected: .offline
        case .needsPairing: .needsPairing
        case nil: .checking
        }
    }

    static func disambiguatingEndpoint(
        _ endpoint: String,
        for name: String,
        among names: [String]
    ) -> String? {
        let matchingNames = names.filter {
            $0.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
        guard matchingNames.count > 1,
              let components = URLComponents(string: endpoint),
              let host = components.host else { return nil }

        return components.port.map { "\(host):\($0)" } ?? host
    }

    static func directEnvironments(
        in environments: [FeatureEnvironment]
    ) -> [FeatureEnvironment] {
        environments.enumerated()
            .filter { $0.element.source == .direct }
            .sorted { first, second in
                if first.element.isEnabled != second.element.isEnabled {
                    return first.element.isEnabled
                }
                return first.offset < second.offset
            }
            .map(\.element)
    }

}

#endif
