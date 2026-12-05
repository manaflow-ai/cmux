@testable import CmuxNextBrowser
import Testing

/// `agent.chat.memory` names a Chromium chat's process by its page's renderer client ids. Before,
/// every Chromium chat read `pid: null`, so `cmux app perf doctor` put all of them in
/// `chats_without_process` and wrote no per-chat row.
@Suite struct CEFChatRendererPidTests {
    private let helpers = [
        ChromiumHelperProcess(pid: 900, kind: .gpu),
        ChromiumHelperProcess(pid: 901, kind: .renderer(clientID: 7)),
        ChromiumHelperProcess(pid: 902, kind: .renderer(clientID: 8)),
        ChromiumHelperProcess(pid: 903, kind: .extensionRenderer),
    ]

    @Test func namesTheMainFramesRenderer() {
        #expect(CEFEngine.rendererPid(clients: [8, 7], helpers: helpers) == 902)
    }

    @Test func skipsAClientWhoseRendererIsNotUp() {
        #expect(CEFEngine.rendererPid(clients: [5, 7], helpers: helpers) == 901)
    }

    @Test func noLiveRendererIsNil() {
        #expect(CEFEngine.rendererPid(clients: [5], helpers: helpers) == nil)
        #expect(CEFEngine.rendererPid(clients: [], helpers: helpers) == nil)
    }
}
