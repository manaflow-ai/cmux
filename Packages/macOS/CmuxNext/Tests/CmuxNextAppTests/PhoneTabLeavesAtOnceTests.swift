import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextPhone
@testable import CmuxNextTabs
import Foundation
import Testing

/// Cmd-T on a phone tab: the pane's paint hold kept the phone tab on screen until the New Tab page
/// painted, so the simulator stayed drawn over the new tab's chrome for a frame or more (2026-12-11
/// feedback: "the simulator lingers on screen a bit longer than it should"). A phone tab leaves in
/// the switch's own transaction; other content still waits for the next tab's first frame.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PhoneTabLeavesAtOnceTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func newTabPage() throws -> (AgentPaneView, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "phone-leaves-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "index.html")
        try Data("<html><body>New Tab</body></html>".utf8).write(to: file)
        return (try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file))), directory)
    }

    private func pane() -> PaneContentView {
        let tabs = [TabItem(id: TabID("phone"), title: "Phone"), TabItem(id: TabID("new"), title: "New Tab")]
        let pane = PaneContentView(stripModel: TabStripModel(tabs: tabs), reveal: LaunchReveal(deadline: .zero))
        pane.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        return pane
    }

    @Test func aPhoneTabIsOffScreenInTheSwitchThatLeavesIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "phone-leaves-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let phone = PhoneTabView(service: PhoneService(backend: NoPhones(), recordings: folder.appending(path: "recordings"),
                                                       scratch: folder.appending(path: "scratch")), device: nil)
        defer { phone.close() }
        let phoneTab = InternalPageView(key: LocalPageTab.makeKey(.phone), page: .phone, content: phone)
        let (newTab, directory) = try newTabPage()
        defer { newTab.close(); try? FileManager.default.removeItem(at: directory) }
        let pane = pane()
        pane.show(phoneTab)
        pane.layoutSubtreeIfNeeded()
        try #require(newTab.awaitsFirstPaint, "the New Tab page has not painted: a hold would keep what showed")

        pane.show(newTab)

        #expect(pane.paintHold.kept == nil, "the phone tab was kept on screen until the New Tab page painted")
        #expect(pane.content === newTab)
        #expect(newTab.alphaValue == 1, "the New Tab page shows in the switch")
    }

    /// The same switch from another page tab still keeps it until the New Tab page paints (no empty frame).
    @Test func anotherPageTabStillWaitsForTheNextTabsFirstFrame() throws {
        let other = InternalPageView(key: LocalPageTab.makeKey(.settings), page: .settings, content: NSView())
        let (newTab, directory) = try newTabPage()
        defer { newTab.close(); try? FileManager.default.removeItem(at: directory) }
        let pane = pane()
        pane.show(other)
        pane.layoutSubtreeIfNeeded()
        pane.show(newTab)
        #expect(pane.paintHold.kept === other)
        pane.paintHold.end()
    }
}

/// A Mac with no phones.
private struct NoPhones: PhoneBackend {
    struct Absent: Error {}
    func devices() async throws -> [PhoneDevice] { [] }
    func capabilities(for device: PhoneDevice) -> PhoneCapabilities { [] }
    func boot(_ id: PhoneDeviceID) async throws { throw Absent() }
    func shutdown(_ id: PhoneDeviceID) async throws { throw Absent() }
    func screenshot(_ id: PhoneDeviceID, to file: URL) async throws { throw Absent() }
    func startVideo(_ id: PhoneDeviceID, to file: URL) async throws -> any PhoneRunningCommand { throw Absent() }
    func startLog(_ id: PhoneDeviceID, to file: URL) async throws -> (any PhoneRunningCommand)? { nil }
    func send(_ input: PhoneInput, to id: PhoneDeviceID) async throws { throw Absent() }
}
