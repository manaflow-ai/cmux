import AppKit
import ObjectiveC
import SwiftUI
import Testing
@testable import CmuxRemoteLayerKit
@testable import CmuxRemoteLayerWire

/// Which of the SDK's steps keeps an assistive app's request from moving the focus from one field to another.
@MainActor @Suite("Scratch focus steps", .serialized) struct FocusStepsScratchTests {
    @MainActor static var calls: [String] = []
    final class Field: NSTextField {
        override func setAccessibilityFocused(_ focused: Bool) { FocusStepsScratchTests.calls.append("\(stringValue).setFocused(\(focused))"); super.setAccessibilityFocused(focused) }
        override func becomeFirstResponder() -> Bool { let done = super.becomeFirstResponder(); FocusStepsScratchTests.calls.append("\(stringValue).become \(done)"); return done }
        override var acceptsFirstResponder: Bool { let yes = super.acceptsFirstResponder; FocusStepsScratchTests.calls.append("\(stringValue).accepts \(yes)"); return yes }
    }

    static func request(_ element: NSObject) -> Bool {
        let kind = NSClassFromString("NSAccessibilityAttributeAccessorInfo") as! NSObject.Type
        let accessor = kind.init(), set = NSSelectorFromString("setSetter:"), typed = NSSelectorFromString("setReturnType:")
        accessor.perform(NSSelectorFromString("setAttribute:"), with: "AXFocused")
        unsafeBitCast(accessor.method(for: set)!, to: (@convention(c) (NSObject, Selector, Selector) -> Void).self)(accessor, set, #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)))
        unsafeBitCast(accessor.method(for: typed)!, to: (@convention(c) (NSObject, Selector, Int) -> Void).self)(accessor, typed, 1)
        let send = #selector(RemoteLayerAttributeAccessorMethods.setAttributeValue(for:withValue:))
        return unsafeBitCast(accessor.method(for: send)!, to: (@convention(c) (NSObject, Selector, AnyObject?, AnyObject?) -> Bool).self)(accessor, send, element, NSNumber(value: true))
    }

    static func who(_ window: NSWindow) -> String {
        guard let responder = window.firstResponder else { return "nobody" }
        return ((responder as? NSTextView)?.delegate as? NSTextField)?.stringValue ?? "\(type(of: responder))"
    }

    static func fields(in view: NSView) -> (Field, Field) {
        let first = Field(string: "first"), second = Field(string: "second")
        first.frame = NSRect(x: 0, y: 0, width: 100, height: 24)
        second.frame = NSRect(x: 0, y: 40, width: 100, height: 24)
        view.addSubview(first)
        view.addSubview(second)
        return (first, second)
    }

    static func tell(_ step: String, _ window: NSWindow, _ first: Field, _ second: Field) {
        for (name, target) in [("cell", second.cell! as NSObject), ("field", second as NSObject)] {
            let start = window.makeFirstResponder(first)
            calls = []
            let done = request(target)
            print("STEP \(step), \(name): start \(start), answered \(done), focus on \(who(window)), class \(NSStringFromClass(object_getClass(NSApp)!)), key \(window.isKeyWindow) \(calls)")
        }
    }

    static func plain() -> (NSWindow, Field, Field) {
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let (first, second) = fields(in: window.contentView!)
        window.orderBack(nil)
        return (window, first, second)
    }

    @Test func steps() async throws {
        _ = NSApplication.shared
        let (window, first, second) = Self.plain()
        func tell(_ step: String) { Self.tell(step, window, first, second) }
        tell("0 plain")
        RemoteLayerApplication.adopt(NSApp)
        tell("1 adopt")
        RemoteLayerScrolling.useMainThreadScrolling()
        tell("2 scrolling")
        RemoteLayerAccessibility.enableClientAccessibility(NSApp)
        tell("3 client accessibility")
        print("STEP serve \(RemoteLayerRemoteElement.serveRemotely())")
        tell("4 remote app")
        print("STEP listening \(RemoteLayerAccessibilityRequests.listening)")
        tell("5 listener")
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)), (one, two) = Self.fields(in: content)
        let pane = try RemoteLayerAccessibilityHostTests.Pane(content)
        try await pane.until { pane.surface != nil }
        tell("6 a pane open, plain window")
        Self.tell("6 a pane open, in the pane", try #require(pane.surface?.window), one, two)
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        tell("7 offered, plain window")
        Self.tell("7 offered, in the pane", try #require(pane.surface?.window), one, two)
        // The same requests from a turn of the run loop's own, not in this task.
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            RunLoop.main.add(Timer(timeInterval: 0.05, repeats: false) { _ in MainActor.assumeIsolated {
                tell("8 from a timer, plain window")
                if let shown = pane.surface?.window { Self.tell("8 from a timer, in the pane", shown, one, two) }
                done.resume()
            } }, forMode: .common)
        }
        pane.close()
        window.close()
    }
}
