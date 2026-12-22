#if DEBUG
import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// `debug.remote_layer {op: "input"}`: the paced drag a frame-rate check drives through a DEV build.
@MainActor @Suite(.serialized)
struct RemoteLayerPaneDebugInputTests {
    @Test func aPacedDragReachesTheHelperAsADownDragsAndAnUp() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(launcher)
        for (event, x) in [("down", 20.0), ("dragged", 60.0), ("dragged", 90.0), ("up", 90.0)] {
            #expect(session.view.debugInput(["event": event, "x": x, "y": 110.0]) == nil)
        }
        func mice() -> [RemoteLayerMessage.Mouse] {
            helper.messages.compactMap { if case .mouse(let mouse) = $0 { mouse } else { nil } }
        }
        try await RemoteLayerPaneSessionTests.until { mice().contains { $0.kind == .up } }
        let drag = mice().filter { [.down, .dragged, .up].contains($0.kind) }
        #expect(drag.map(\.kind) == [.down, .dragged, .dragged, .up])
        #expect(drag.map(\.x) == [20, 60, 90, 90])
        #expect(drag.allSatisfy { abs($0.y - 110) < 0.001 })
        // Where a check crops the display to the pane: the pane's size, somewhere on screen.
        let rect = session.view.debugScreenRect
        #expect(rect.count == 4)
        #expect(rect.suffix(2) == [480, 320])
        window.close()
    }
}
#endif
