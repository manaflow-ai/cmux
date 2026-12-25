public import CmuxNextCloud
public import CmuxNextCodeRouter

extension CloudAuth: CodeRouterAccountSource {
    public var codeRouterAccountID: String? { isSignedIn ? user?.id : nil }
    public var codeRouterScopeVersion: (session: UInt64, team: UInt64) { (coordinator.authSessionGeneration, coordinator.authTeamScopeGeneration) }
}
