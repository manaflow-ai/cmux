public import AppKit

extension ExpectedActivity {
    /// Notes every input event the app receives as `.input` (one atomic add each), so the busy watchdog reads CPU
    /// use during input as expected. Answers the monitor; `NSEvent.removeMonitor` ends it.
    @MainActor public func monitorInput() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                    .leftMouseDragged, .rightMouseDragged, .scrollWheel,
                                                    .mouseMoved, .magnify, .swipe]) { [self] event in
            note(.input)
            return event
        }
    }
}
