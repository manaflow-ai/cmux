import AppKit
@testable import CmuxNextTerminal
import Foundation
import GhosttyNextKit
import Testing

@MainActor
struct TerminalSurfaceTrackingAreaTests {
    @Test func terminalSurfaceKeepsItsVisibleRectTrackingAreaAcrossUpdates() throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let (_, continuation) = AsyncStream<TerminalOutgoing>.makeStream()
        defer { continuation.finish() }
        let view = TerminalSurfaceView(
            io: GHOSTTY_SURFACE_IO_MANUAL,
            input: TerminalInputSink(continuation: continuation),
            session: nil
        )
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        view.updateTrackingAreas()
        let area = try #require(view.trackingArea)
        #expect(area.options == [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .cursorUpdate, .inVisibleRect])
        #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)

        for step in 1...5 {
            view.frame = NSRect(x: 0, y: 0, width: 320 + CGFloat(step * 8), height: 240)
            view.updateTrackingAreas()
            view.syncPointerTracking()
            #expect(view.trackingArea === area)
            #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)
        }

        view.removeTrackingArea(area)
        view.updateTrackingAreas()
        let recreated = try #require(view.trackingArea)
        #expect(recreated !== area)
        #expect(view.trackingAreas.filter { $0.owner === view }.count == 1)
    }
}
