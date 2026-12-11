public import CmuxNextSettings

extension RemoteLocalhostService {
    /// A control verb this service answers: its method name and its reply to a call's params.
    public typealias DebugVerb = (name: String, run: @MainActor @Sendable ([String: JSONValue]) -> JSONValue)

    /// `debug.host_open.attend` and `debug.host_open.state` (``hostOpenDebugAttend(_:)``, ``hostOpenDebugState(_:)``),
    /// which the App's control router registers (tagged DEV builds).
    public var hostOpenDebugVerbs: [DebugVerb] {
        [
            ("debug.host_open.attend", { [weak self] in self?.hostOpenDebugAttend($0) ?? .null }),
            ("debug.host_open.state", { [weak self] in self?.hostOpenDebugState($0) ?? .null }),
        ]
    }
}
