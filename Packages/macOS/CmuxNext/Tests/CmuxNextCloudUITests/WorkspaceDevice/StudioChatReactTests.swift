@testable import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

@MainActor
struct StudioChatReactTests {
    private final class Helper: StudioTransport {
        var receive: (@MainActor @Sendable (Data) -> Void)?
        var ended: (@MainActor @Sendable () -> Void)?
        func start(receive: @escaping @MainActor @Sendable (Data) -> Void, ended: @escaping @MainActor @Sendable () -> Void) {
            self.receive = receive
            self.ended = ended
        }
        func stop() {}
        func save(_ state: StudioLayout, receipt: String, failed: @escaping @MainActor @Sendable () -> Void) {}
        func send(_ message: StudioMessage) -> Bool { true }
    }

    private func row(_ seq: Int, _ kind: String = "text") -> StudioMessage {
        ["seq": seq, "at": 1_000 + seq, "kind": kind, "turn": "t", "text": "\(seq)"]
    }

    @Test func aPublishCarriesOnlyTheRowsThePageLacks() {
        let log = StudioLog()
        var copy = StudioPageCopy()
        log.merge([row(5), row(6)], initial: true)
        #expect(copy.rows(of: log, whole: true).rows.map(\.seq) == [5, 6])
        log.merge([row(7)])
        // A second page gets the whole log and leaves the first page's place alone.
        #expect(copy.rows(of: log, whole: true).rows.count == 3)
        let fresh = copy.rows(of: log, whole: false)
        #expect(fresh.after == 6 && fresh.rows.map(\.seq) == [7] && fresh.rows[0].at == 1_007)
        #expect(copy.rows(of: log, whole: false).rows.isEmpty)
        // Older history and a row that fills a gap send the log again.
        log.merge([row(3)])
        let older = copy.rows(of: log, whole: false)
        #expect(older.after == 0 && older.rows.map(\.seq) == [3, 5, 6, 7])
        log.merge([row(4), row(8)])
        #expect(copy.rows(of: log, whole: false).rows.map(\.seq) == [3, 4, 5, 6, 7, 8])
        #expect(copy.rows(of: StudioLog(), whole: false).after == 0)
    }

    @Test func onlyADraftThePageDidNotWriteMovesTheEpoch() {
        var copy = StudioPageCopy()
        let first = copy.epoch(for: "")
        copy.typed("Fix it")
        #expect(copy.epoch(for: "Fix it") == first)
        copy.typed("")
        #expect(copy.epoch(for: "") == first)
        // A refused send gives its text back.
        #expect(copy.epoch(for: "Fix it") == first + 1)
        #expect(copy.epoch(for: "Fix it") == first + 1)
    }

    @Test func aMessageSentWhileCloudIsAwayStaysTheDraft() throws {
        let host = StudioDeviceTests.Window()
        let device = StudioDevice(host: host, machineID: "paired", store: DaemonStore())
        _ = device.create(mode: .chat, agent: .codex)
        let work = try #require(device.layout.works.first)
        let tab = try #require(work.panes.first?.tabs.first)
        let page = StudioChatPage(work: work.id, tab: tab.id, device: device)
        page.reactPerform(.submit("Fix it"))
        #expect(device.tab(tab.id)?.draft == "Fix it" && device.tab(tab.id)?.pending == nil)
        page.reactPerform(.configure(effort: "high", mode: nil))
        #expect(device.tab(tab.id)?.effort == "high" && device.tab(tab.id)?.mode == "")
        // The first message fixes the agent.
        device.update(tab.id) { $0.sent = true }
        page.reactPerform(.agent(.claude))
        #expect(device.tab(tab.id)?.agent == .codex)
        device.stop()
    }

    @Test(arguments: [
        (["type": "device", "state": "busy", "id": StudioKey.make()], "already open in another copy"),
        (["type": "offline", "state": "missing", "text": "Install fexe-thin to use Cloud."], "Install fexe-thin")
    ])
    func theHelpersReasonOutlivesItsExit(message: [String: String], says: String) throws {
        let host = StudioDeviceTests.Window()
        let helper = Helper()
        let device = StudioDevice(host: host, machineID: "paired", store: DaemonStore())
        device.bridge = helper
        device.start()
        helper.receive?(try JSONSerialization.data(withJSONObject: message))
        helper.ended?()
        #expect(device.link == .missing && device.detail.contains(says))
        #expect(!device.bridgeAlive)
        device.stop()
    }

    @Test func aPageIntentIsCheckedBeforeTheChatHearsIt() throws {
        func intent(_ op: String, _ params: [String: CmuxNextSettings.JSONValue] = [:]) throws -> StudioPageIntent {
            try StudioPageIntent(op: "cmux.cloudStudio." + op, params: .object(params))
        }
        #expect(try intent("configure", ["effort": .string("high")]) == .configure(effort: "high", mode: nil))
        #expect(try intent("agent", ["agent": .string("pi")]) == .agent(.pi))
        #expect(throws: PageError.self) { try intent("configure", ["mode": .string("root")]) }
        #expect(throws: PageError.self) { try intent("openUrl", ["url": .string("file:///etc/passwd")]) }
        #expect(throws: PageError.self) { try intent("submit") }
        #expect(throws: PageError.self) { try intent("unknown") }
    }

    /// The transcript compiles a WebAssembly module: under the strict policy the first message emptied the page.
    @Test func thePagePolicyLetsTheTranscriptDraw() {
        #expect(PageDescriptor.cloudStudio.csp.header.contains("'wasm-unsafe-eval'"))
        #expect(!PageDescriptor.cloudStudio.csp.header.contains("connect-src"))
        // Agent Chat Zoom sizes this chat as it does a local one.
        #expect(PageDescriptor.cloudStudio.followsChatZoom)
    }
}
