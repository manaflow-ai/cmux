import AppKit
@testable import CmuxRemoteLayerKit
import SwiftUI
import Testing

/// Scratch only: presses controls in a helper's window over and over, as an assistive app's request carries them out.
@MainActor @Suite("Scratch presses", .serialized)
struct PressScratchTests {
    struct Content: View { var body: some View { VStack { Button("Save") {}; Toggle("Flag", isOn: .constant(false)).toggleStyle(.checkbox) } } }
    @Test(arguments: 0..<12) func press(_ round: Int) async throws {
        _ = ExitTrace.on
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)), shown = NSHostingView(rootView: Content())
        shown.frame = NSRect(x: 0, y: 40, width: 300, height: 160)
        let check = NSButton(checkboxWithTitle: "Kit", target: nil, action: nil), push = NSButton(title: "Push", target: nil, action: nil)
        check.frame = NSRect(x: 0, y: 0, width: 100, height: 30)
        push.frame = NSRect(x: 120, y: 0, width: 100, height: 30)
        for view in [shown, check, push] { content.addSubview(view) }
        let surface = RemoteLayerSurface(view: content)
        RemoteLayerAccessibility.enableClientAccessibility(NSApplication.shared)
        surface.window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(40))
        let press = NSSelectorFromString("accessibilityPerformPress")
        func all(_ object: NSObject) -> [NSObject] {
            let children = (object as? any NSAccessibilityProtocol)?.accessibilityChildren() as? [NSObject]
                ?? (object.responds(to: NSSelectorFromString("accessibilityChildren")) ? object.perform(NSSelectorFromString("accessibilityChildren"))?.takeUnretainedValue() as? [NSObject] : nil) ?? []
            return children.flatMap { [$0] + all($0) }
        }
        var pressed = 0
        for element in all(surface.window) where element.responds(to: press) { _ = element.perform(press); pressed += 1; try await Task.sleep(for: .milliseconds(10)) }
        #expect(check.state == .on || pressed > 0)
        print("PRESSED \(pressed)")
        surface.window.close()
    }
}
