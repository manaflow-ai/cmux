@testable import CmuxNextDaemon
import Testing

/// Leo 2026-12-10: "im seeing some workspaces come in or out of existence". Every workspace create and close logs
/// whether a control-socket action or the app asked, and the app frames that sent it.
struct WorkspaceLifecycleLogTests {
    @Test func onlyWorkspaceCreatesAndClosesAreLogged() {
        #expect(WorkspaceLifecycleLog.logs("create-workspace"))
        #expect(WorkspaceLifecycleLog.logs("close-workspace"))
        #expect(WorkspaceLifecycleLog.logs("close-workspaces"))
        #expect(!WorkspaceLifecycleLog.logs("new-frontend-browser-tab"))
        #expect(!WorkspaceLifecycleLog.logs("move-tab-to-workspace"))
    }

    @Test func theLineNamesTheAskerAndTheAppFrames() {
        let stack = [
            "0   CmuxNextDaemon   0x1 WorkspaceLifecycleLog.note + 1",
            "1   CmuxNextDaemon   0x2 DaemonConnection.request + 2",
            "2   libswift_Concurrency.dylib 0x3 swift_task + 3",
            "3   cmux   0x4 BrowserPageRequests.openInNewWorkspace + 4",
            "4   cmux   0x5 WorkspaceHandlers.show + 5",
        ]
        let line = WorkspaceLifecycleLog.line("create-workspace", control: false, stack: stack)
        #expect(line == "workspace create-workspace by=app from=BrowserPageRequests.openInNewWorkspace + 4 < WorkspaceHandlers.show + 5")
        #expect(WorkspaceLifecycleLog.line("close-workspace", control: true, stack: []).hasPrefix("workspace close-workspace by=control"))
    }
}
