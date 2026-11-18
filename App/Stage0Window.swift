// THROWAWAY experiment A (lane/fresh-install-expA, not for merge): the stub's first window.
import AppKit
import QuartzCore

/// Shows the stage-0 window, ordered front and committed, and closes it when the app's first
/// window is on screen. Called by App/main.swift once NSApp is the app's CmuxApplication.
///
/// TODO(launch-stage0-window): this body is theirs to replace with LaunchShell
/// (CmuxNextDesign/Launch/LaunchShell.swift, cmux#45118): the start of LaunchShell.show(title:) and
/// LaunchShellImageView, the saved image, with the frame and look decided by cmux_launch_shell_plan
/// (cmux#45089, cmux#45389). Here: a plain NSWindow at the app's default size, the system window
/// background, nothing linked beyond AppKit.
@MainActor func showStage0Window() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    window.isExcludedFromWindowsMenu = true
    window.tabbingMode = .disallowed
    window.animationBehavior = .none
    window.backgroundColor = .windowBackgroundColor
    window.center()
    window.orderFront(nil)
    window.displayIfNeeded()
    CATransaction.flush()
    Stage0Handover.shown = Stage0Handover(window: window)
}

/// Closes the stage-0 window when another window is on screen (key, main, or visible): a rough handover.
@MainActor final class Stage0Handover: NSObject {
    static var shown: Stage0Handover?
    let window: NSWindow

    init(window: NSWindow) {
        self.window = window
        super.init()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
        }
    }

    @objc func windowChanged(_ note: Notification) {
        guard let other = note.object as? NSWindow, other !== window, other.isVisible,
              other.occlusionState.contains(.visible) || other.isKeyWindow else { return }
        NotificationCenter.default.removeObserver(self)
        window.orderOut(nil)
        window.close()
        Self.shown = nil
    }
}
