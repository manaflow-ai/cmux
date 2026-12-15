import Foundation
import Testing
@testable import CmuxNextRemoteView

@MainActor
@Suite("RemoteInputController hot-path optimizations")
struct RemoteInputControllerHotPathTests {
    private final class RecordingSink: RemoteViewInputSink {
        var events: [RemoteInputEvent] = []
        func send(_ event: RemoteInputEvent) { events.append(event) }
    }

    @Test func pointerDeduplicatesIdenticalPixelsAndResetsOnDeactivateOrReset() {
        let controller = RemoteInputController()
        let sink = RecordingSink()
        controller.sink = sink
        controller.isActive = true

        controller.pointer((x: 100, y: 200))
        controller.pointer((x: 100, y: 200))
        controller.pointer((x: 100, y: 200))
        #expect(sink.events == [.pointer(x: 100, y: 200)])

        controller.pointer((x: 101, y: 200))
        #expect(sink.events == [.pointer(x: 100, y: 200), .pointer(x: 101, y: 200)])

        controller.resetPointerDedupe()
        controller.pointer((x: 101, y: 200))
        #expect(sink.events.count == 3)

        controller.isActive = false
        controller.isActive = true
        controller.pointer((x: 101, y: 200))
        #expect(sink.events.count == 4)
    }

    @Test func tisCacheReadsOncePerInputSourceAndInvalidatesOnSwitch() {
        var activeSource: String? = "com.apple.keylayout.US"
        var asciiReads = 0
        var layoutReads = 0
        let usData = Data([1, 2, 3, 4])
        let jpData = Data([5, 6, 7, 8])

        let cache = RemoteInputTISCache(
            currentSourceID: { activeSource },
            readASCIICapable: {
                asciiReads += 1
                return activeSource == "com.apple.keylayout.US"
            },
            readLayoutData: {
                layoutReads += 1
                return activeSource == "com.apple.keylayout.US" ? usData : jpData
            }
        )

        #expect(cache.isASCIICapable() == true)
        #expect(cache.isASCIICapable() == true)
        #expect(asciiReads == 1)

        #expect(cache.unicodeLayoutData() == usData)
        #expect(cache.unicodeLayoutData() == usData)
        #expect(layoutReads == 1)

        // Switching input sources immediately invalidates both cached values.
        activeSource = "com.apple.inputmethod.Kotoeri.Japanese"
        #expect(cache.isASCIICapable() == false)
        #expect(asciiReads == 2)
        #expect(cache.unicodeLayoutData() == jpData)
        #expect(layoutReads == 2)

        // Nil source ID bypasses caching safely.
        activeSource = nil
        #expect(cache.isASCIICapable() == false)
        #expect(asciiReads == 3)
    }
}
