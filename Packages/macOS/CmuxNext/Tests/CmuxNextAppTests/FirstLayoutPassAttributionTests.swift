import AppKit
import CmuxNextDesign
import ObjectiveC
import Testing

/// startup-under-100ms: the launch's first window layout pass (about 100 ms of a 120-workspace relaunch, nothing marked
/// inside it) is timed by view class, each class's own `layout()` time with its subviews' taken out, plus the rest of
/// the pass, and handed once to `LayoutPassGuard.onFirstPass` (the launch-times row's `binders`, `layout.*`).
@MainActor
@Suite(.serialized)
struct FirstLayoutPassAttributionTests {
    final class SlowParent: NSView {
        override func layout() {
            super.layout()
            usleep(8_000)
            child.needsLayout = true
            child.layoutSubtreeIfNeeded()
        }
        let child = SlowChild(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    }

    final class SlowChild: NSView {
        override func layout() {
            // This override is invisible to the base implementation's layout counter.
            usleep(20_000)
        }
    }

    @Test func classesGetTheirOwnTimeOnce() {
        let guardian = LayoutPassGuard.shared
        guardian.install()
        guardian.rearmFirstPassAttributionForTesting()
        var handed: [[String: Double]] = []
        let before = guardian.onFirstPass
        let wasTimingOverrides = guardian.timesFirstPassOverrides
        guardian.onFirstPass = { handed.append($0) }
        guardian.timesFirstPassOverrides = true
        defer {
            guardian.onFirstPass = before
            guardian.timesFirstPassOverrides = wasTimingOverrides
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let parent = SlowParent(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        parent.addSubview(parent.child)
        window.contentView?.addSubview(parent)
        parent.needsLayout = true

        let method = class_getInstanceMethod(SlowChild.self, #selector(NSView.layout))
        let original = method.map { unsafeBitCast(method_getImplementation($0), to: UInt.self) }
        guardian.timingFirstPass(in: window) { window.layoutIfNeeded() }
        // The original override is back before any subsequent window layout.
        #expect(original != nil)
        #expect(method.map { unsafeBitCast(method_getImplementation($0), to: UInt.self) } == original)
        guardian.timingFirstPass(in: window) { window.layoutIfNeeded() }

        #expect(handed.count == 1)
        let times = handed.first ?? [:]
        let parentMs = times["layout.SlowParent"] ?? 0
        let childMs = times["layout.SlowChild"] ?? 0
        #expect(childMs >= 18)
        #expect(parentMs >= 6 && parentMs < 18) // its child's 20 ms is not counted twice
        #expect(times["layout.(outside view layout)"] != nil)
        #expect(guardian.passesByClass.contains { $0.viewClass == "SlowParent" })
        #expect(!guardian.passesByClass.contains { $0.viewClass == "SlowChild" })
    }
}
