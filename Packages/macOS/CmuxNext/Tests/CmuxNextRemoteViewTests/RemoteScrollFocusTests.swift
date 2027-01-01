import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor
@Suite struct RemoteScrollFocusTests {
    private final class RecordingSink: RemoteViewInputSink {
        var events: [RemoteInputEvent] = []
        func send(_ event: RemoteInputEvent) { events.append(event) }
    }

    private func scroll(_ controller: RemoteInputController, _ delta: Double) {
        controller.scroll(deltaX: delta, deltaY: -delta, precise: true, phase: [], momentumPhase: [])
    }

    @Test func uninterruptedScrollKeepsItsRemainder() {
        let controller = RemoteInputController()
        let sink = RecordingSink()
        controller.sink = sink
        controller.isActive = true

        scroll(controller, 0.009)
        #expect(sink.events.isEmpty)
        scroll(controller, 0.002)
        #expect(sink.events == [.scrollPhased(dx: 1, dy: -1, precise: true, phase: 0, momentum: 0)])
    }

    @Test func losingFocusClearsTheRemainderAndIgnoresInactiveScroll() {
        let controller = RemoteInputController()
        let sink = RecordingSink()
        controller.sink = sink
        controller.isActive = true

        scroll(controller, 0.009)
        #expect(sink.events.isEmpty)
        controller.isActive = false
        scroll(controller, 1)
        #expect(sink.events.isEmpty)
        controller.isActive = true

        scroll(controller, 0.002)
        #expect(sink.events.isEmpty)
        scroll(controller, 0.008)
        #expect(sink.events == [.scrollPhased(dx: 1, dy: -1, precise: true, phase: 0, momentum: 0)])
    }

    @Test func explicitlyReleasingInputClearsTheRemainder() {
        let controller = RemoteInputController()
        let sink = RecordingSink()
        controller.sink = sink
        controller.isActive = true

        scroll(controller, 0.009)
        #expect(sink.events.isEmpty)
        controller.releaseAll()

        scroll(controller, 0.002)
        #expect(sink.events.isEmpty)
        scroll(controller, 0.008)
        #expect(sink.events == [.scrollPhased(dx: 1, dy: -1, precise: true, phase: 0, momentum: 0)])
    }
}
