import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct ToastShadowProbeTests {
    @Test func opacityBeforeAndAfterTheAdd() {
        let toast = CmuxToastView(toast: CmuxToast(id: "hint", message: "Option or Shift + drag selects text"), style: .standard)
        func say(_ at: String) { print("PROBE toast \(at): opacity \(toast.layer?.shadowOpacity ?? -1) radius \(toast.layer?.shadowRadius ?? -1)") }
        say("made")
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 500, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        root.wantsLayer = true
        root.addSubview(toast)
        say("added")
        window.contentView = root
        toast.frame = NSRect(x: 40, y: 40, width: 300, height: 60)
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        say("shown")
        for _ in 0..<20 { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        say("two seconds later")
    }
}
