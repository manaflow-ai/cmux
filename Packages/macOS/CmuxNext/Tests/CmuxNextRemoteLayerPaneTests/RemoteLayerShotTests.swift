import AppKit
import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Foundation
import ImageIO
import Testing

/// `remoteLayer.shot` (`cmux helper shot`): a pane's picture as its helper draws it, for an agent that cannot see the
/// pane. It is another app's content, so only cmux's own code and programs started inside cmux get it; a helper that
/// gives none, or a pane whose helper is not running, is an error that says so.
@MainActor @Suite(.serialized)
struct RemoteLayerShotTests {
    @MainActor private final class NoActions: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    /// The router the App registers the pane methods on, with `caller` as the kernel's process for every connection.
    private static func router(_ panes: RemoteLayerPanes, caller: ControlCallerProcess?) -> ControlRouter {
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
        router.register(RemoteLayerControlMethods.make(panes, appBundle: URL(filePath: "/nonexistent.app"), caller: { _ in caller },
                                                       open: { _, _ in [:] }))
        return router
    }

    private static func code(_ panes: RemoteLayerPanes, caller: ControlCallerProcess?, connection: ControlConnectionID,
                             method: String = "remoteLayer.shot") async -> String? {
        let request = ControlRequest(id: "1", method: method, params: ["tab": "no-such-tab"])
        guard case .failure(let error) = await router(panes, caller: caller).handle(request, connection: connection) else { return nil }
        return error.code
    }

    /// A pane's accessibility tree carries each node's value, which for a text field is what the person typed. Any
    /// program of the person's outside cmux could read it while the picture was withheld. It is read by whom the
    /// picture is: a program outside cmux (or one cmux cannot see) is refused before any tab is read, and an agent at a
    /// cmux terminal and cmux's own code reach the tabs (here: no such tab, the reply's own refusal).
    @Test func onlyCallersInsideCmuxGetAPanesTree() async {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let socket = ControlConnectionID(rawValue: 7)
        let outside = ControlCallerProcess(pid: 9, insideCmux: false, name: "node")
        let inside = ControlCallerProcess(pid: 9, insideCmux: true, name: "claude")
        let tree = "remoteLayer.tree"
        #expect(await Self.code(panes, caller: outside, connection: socket, method: tree) == "outside_cmux")
        #expect(await Self.code(panes, caller: nil, connection: socket, method: tree) == "outside_cmux")
        let reached = await Self.code(panes, caller: inside, connection: socket, method: tree)
        #expect(reached != nil && reached != "outside_cmux", "an agent inside cmux reaches the tabs: \(reached ?? "no refusal")")
        let own = await Self.code(panes, caller: nil, connection: .inProcess, method: tree)
        #expect(own != nil && own != "outside_cmux", "cmux's own code reaches the tabs: \(own ?? "no refusal")")
        let message = RemoteLayerControlMethods.treeOutsideCmux["error"] as? String
        #expect(message?.contains("cmux helper tree") == true && message?.contains("from a cmux terminal") == true)
        #expect(RemoteLayerControlMethods.treeOutsideCmux["code"] as? String == RemoteLayerControlMethods.outsideCmux["code"] as? String)
    }

    /// A program outside cmux (or one cmux cannot see) is refused before any tab is read, with a message that says where
    /// to run it; an agent at a cmux terminal and cmux's own code reach the tabs (here: no such tab).
    @Test func onlyCallersInsideCmuxGetAPanesPicture() async {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let socket = ControlConnectionID(rawValue: 7)
        let outside = ControlCallerProcess(pid: 9, insideCmux: false, name: "node")
        let inside = ControlCallerProcess(pid: 9, insideCmux: true, name: "claude")
        #expect(await Self.code(panes, caller: outside, connection: socket) == "outside_cmux")
        #expect(await Self.code(panes, caller: nil, connection: socket) == "outside_cmux")
        #expect(await Self.code(panes, caller: inside, connection: socket) == "not_found")
        #expect(await Self.code(panes, caller: nil, connection: .inProcess) == "not_found")
        #expect((RemoteLayerControlMethods.outsideCmux["error"] as? String)?.contains("from a cmux terminal") == true)
        #expect(RemoteLayerControlMethods.readsPictures(socket, inside))
        #expect(!RemoteLayerControlMethods.readsPictures(socket, outside))
    }

    /// The reply carries the helper's picture as a PNG cmux encoded, its pixels, and the pane's size and scale.
    @Test func aRunningHelpersShotIsItsPicture() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(launcher)
        // The helper answers the snapshot request the shot sends.
        let answering = Task {
            try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "snapshot" } }
            guard case .snapshot(let request)? = helper.messages.last(where: { $0.type == "snapshot" }) else { return false }
            helper.send(.picture(.init(id: request.id, png: RemoteLayerPaneSessionTests.tinyPNG, scale: 1)))
            return true
        }
        let shot = await RemoteLayerPanes.shot(session, tab: "rl_1")
        #expect(try await answering.value, "a snapshot request")
        #expect(shot["error"] == nil)
        #expect(shot["tab"] as? String == "rl_1")
        #expect(shot["width"] as? Int == 2)
        #expect(shot["height"] as? Int == 1)
        #expect(shot["size"] as? [CGFloat] == [480, 320])
        #expect(shot["preview"] as? Bool == false)
        let base64 = try #require(shot["png_base64"] as? String)
        let png = try #require(Data(base64Encoded: base64))
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 2 && decoded.height == 1)
        #expect(try RemoteLayerControlMethods.answer(shot) != .null)
        window.close()
    }

    /// A helper that does not answer the snapshot request: an error with code `no_picture` that says so, not a hang.
    @Test func aHelperThatSendsNoPictureIsANoPictureError() async throws {
        let clock = ManualClock()
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(launcher, clock: clock)
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        try await RemoteLayerPaneSessionTests.until { session.phase == .running }
        // The helper stays silent; its 2 seconds pass.
        let silent = Task {
            try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "snapshot" } }
            try await clock.waitForSleeper()
            clock.advance(by: .seconds(2))
        }
        let shot = await RemoteLayerPanes.shot(session, tab: "rl_1")
        try await silent.value
        #expect(shot["code"] as? String == "no_picture")
        #expect((shot["error"] as? String)?.contains("sent no picture") == true)
        #expect(shot["png_base64"] == nil)
        do {
            _ = try RemoteLayerControlMethods.answer(shot)
            Issue.record("no picture is not a reply")
        } catch let error as ControlError {
            #expect(error.code == "no_picture")
        }
        window.close()
    }

    /// A pane whose helper is not running asks nothing and says which phase it is in.
    @Test func aPaneWithNoRunningHelperHasNoPicture() async {
        let empty = RemoteLayerPaneSession(source: nil, launcher: RemoteLayerPaneSessionTests.StandInLauncher())
        let shot = await RemoteLayerPanes.shot(empty, tab: "rl_2")
        #expect(shot["code"] as? String == "no_picture")
        #expect(shot["phase"] as? String == "empty")
        #expect((shot["error"] as? String)?.contains("not running (empty)") == true)
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        #expect(await panes.shot(tab: "rl_3")["code"] as? String == "not_found")
    }
}
