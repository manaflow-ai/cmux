import CmuxNextAgentPane
import CmuxNextSettings
import Foundation

/// Session Info's Remote Control switch (`mobile.allowIPhoneConnections`).
extension IPhoneHostService {
    func wireRemoteControl(isSignedIn: @escaping @MainActor @Sendable () -> Bool,
                           settings: @escaping @MainActor @Sendable () -> SettingsController?) {
        let control = remoteControl
        control.set = { on in
            guard let settings = settings() else { throw CocoaError(.featureUnsupported) }
            try await settings.setSetting(at: MobileSettings.allowIPhoneConnectionsPath, to: .bool(on), by: .user)
        }
        control.state = { [weak self] in
            guard let self, let settings = settings() else { return nil }
            return Self.remoteControlState(signedIn: isSignedIn(), servesPhones: servesPhones,
                                           allowed: settings.snapshot.mobile.allowIPhoneConnections)
        }
    }

    nonisolated static func remoteControlState(signedIn: Bool, servesPhones: Bool, allowed: Bool) -> AgentPaneRemoteControl.State? {
        guard signedIn, servesPhones else { return nil }
        return AgentPaneRemoteControl.State(on: allowed)
    }
}
