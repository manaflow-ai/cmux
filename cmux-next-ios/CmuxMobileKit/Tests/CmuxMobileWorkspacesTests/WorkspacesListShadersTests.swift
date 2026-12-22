#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The list's shader compile lived in a process-wide static; it now lives in the launch's `WorkspacesListShaders`,
/// handed to each list. Lists made from one compile it once; a list made without it still draws.
@MainActor
@Suite struct WorkspacesListShadersTests {
    @Test func twoListsFromTheLaunchShadersCompileOnce() throws {
        let shaders = WorkspacesListShaders()
        let first = WorkspacesMetalController(control: WorkspacesListControl()).makeView(shaders: shaders)
        let second = WorkspacesMetalController(control: WorkspacesListControl()).makeView(shaders: shaders)
        try #require(first.list != nil && second.list != nil)
        #expect(shaders.pipelines.compiles == 1)
    }

    @Test func aListWithoutTheLaunchShadersStillDraws() {
        let view = WorkspacesMetalController(control: WorkspacesListControl()).makeView()
        #expect(view.list != nil)
    }
}
#endif
