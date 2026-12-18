import Testing
@testable import CmuxNextRemoteView

@MainActor
@Suite struct RemoteUpstreamPermissionsTests {
    @Test func providerDelegatesEveryKindToTheOwningApp() async {
        var requested: [RemoteUpstreamKind] = []
        let provider = RemoteUpstreamPermissionsProvider { kind in
            requested.append(kind)
            return kind == .screen
        }

        #expect(await provider.request(.screen))
        #expect(!(await provider.request(.microphone)))
        #expect(requested == [.screen, .microphone])
    }
}
