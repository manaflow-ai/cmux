import CmuxNextDesignTestSupport
import AppKit
@testable import CmuxNextApp
import CmuxNextTestSupport
import Testing

/// macOS 14.0 (23A339): cmux NEXT ended at launch with SIGSEGV in `swift_getObjectType` (NIGHTLY 4700024674801,
/// Tart VM, 2026-12-02; 14.8.7, 15, 26 and 27 passed). When the first window became key, AppKit's text cursor
/// accessory (`-[TUINSCursorUIController updateParentWindowIfNeeded]`) sent `-addChildWindow:ordered:` with a nil
/// child. ShellWindow's Swift override took the child as a nonnull `NSWindow` and asked its dynamic type
/// (`ChildWindowPolicy.admit`), which reads through the nil. These calls make AppKit's call with the nil child,
/// through the Objective-C runtime as AppKit makes it, on a real ShellWindow.
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesOff) struct ShellWindowNilChildWindowTests {
    private typealias AddChild = @convention(c) (NSWindow, Selector, NSWindow?, Int) -> Void
    private typealias RemoveChild = @convention(c) (NSWindow, Selector, NSWindow?) -> Void

    private func shellWindow() -> ShellWindow {
        _ = NSApplication.shared
        let window = ShellWindow(contentRect: CGRect(x: -3000, y: -3000, width: 800, height: 500), styleMask: [.titled, .resizable],
                                 backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        window.orderFrontRegardless()
        return window
    }

    @Test func aNilChildFromAppKitIsIgnored() {
        let window = shellWindow()
        let add = #selector(NSWindow.addChildWindow(_:ordered:))
        unsafeBitCast(window.method(for: add), to: AddChild.self)(window, add, nil, NSWindow.OrderingMode.above.rawValue)
        let remove = #selector(NSWindow.removeChildWindow(_:))
        unsafeBitCast(window.method(for: remove), to: RemoveChild.self)(window, remove, nil)
        #expect((window.childWindows ?? []).isEmpty)
        // A real child still comes and goes through the same override.
        let child = NSPanel(contentRect: CGRect(x: -3000, y: -3000, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: true)
        child.isReleasedWhenClosed = false
        window.addChildWindow(child, ordered: .above)
        #expect(child.parent === window)
        window.removeChildWindow(child)
        #expect(child.parent == nil)
        child.close()
        window.close()
    }
}
