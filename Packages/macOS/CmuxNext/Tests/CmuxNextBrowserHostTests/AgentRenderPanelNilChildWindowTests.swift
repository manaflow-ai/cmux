import AppKit
@testable import CmuxNextBrowserHost
import CmuxNextTestSupport
import Testing

/// macOS 14.0 (23A339) sends `-addChildWindow:ordered:` with a nil child from AppKit's text cursor accessory
/// (`-[TUINSCursorUIController updateParentWindowIfNeeded]`); cmux NEXT ended at launch there when ShellWindow's
/// Swift override read the nil as a nonnull window (ShellWindowNilChildWindowTests). A render window overrides the
/// same method: AppKit's call with the nil child, through the Objective-C runtime as AppKit makes it, is ignored.
@MainActor @Suite(.closesItsWindows) struct AgentRenderPanelNilChildWindowTests {
    private typealias AddChild = @convention(c) (NSWindow, Selector, NSWindow?, Int) -> Void

    @Test func aNilChildFromAppKitIsIgnored() {
        let windows = AgentRenderWindows(windowDraws: { _ in false })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let chrome = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView?.addSubview(chrome)
        #expect(windows.keepRendering(tabID: "tab_nil_child", chrome: chrome, webView: nil))
        guard let panel = windows.panel(for: "tab_nil_child") else { Issue.record("no render window"); return }
        let add = #selector(NSWindow.addChildWindow(_:ordered:))
        unsafeBitCast(panel.method(for: add), to: AddChild.self)(panel, add, nil, NSWindow.OrderingMode.above.rawValue)
        #expect((panel.childWindows ?? []).isEmpty)
        windows.release(tabID: "tab_nil_child")
        window.close()
    }
}
