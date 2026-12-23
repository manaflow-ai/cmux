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
        override func setAccessibilityFocused(_ focused: Bool) { FocusStepsScratchTests.calls.append("\(placeholderString ?? "").setFocused(\(focused))"); super.setAccessibilityFocused(focused) }
        override func becomeFirstResponder() -> Bool { let done = super.becomeFirstResponder(); FocusStepsScratchTests.calls.append("\(placeholderString ?? "").become \(done)"); return done }
        override var acceptsFirstResponder: Bool { let yes = super.acceptsFirstResponder; FocusStepsScratchTests.calls.append("\(placeholderString ?? "").accepts \(yes)"); return yes }
    }

    /// Notes each change of the first responder with the calls that led to it.
    static let watching: Bool = {
        let selector = #selector(NSWindow.makeFirstResponder(_:)), method = class_getInstanceMethod(NSWindow.self, selector)!
        typealias Make = @convention(c) (NSWindow, Selector, NSResponder?) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Make.self)
        let block: @convention(block) (NSWindow, NSResponder?) -> Bool = { window, responder in
            let done = original(window, selector, responder)
            MainActor.assumeIsolated {
                let name = responder.map { ($0 as? NSTextField)?.placeholderString ?? "\(type(of: $0))" } ?? "nil"
                let from = Thread.callStackSymbols.dropFirst(8).prefix(12).map { $0.split(separator: " ", maxSplits: 3).last.map(String.init)?.prefix(70) ?? "" }
                calls.append("MAKE \(name) \(done) < " + from.joined(separator: " < "))
            }
            return done
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        return true
    }()

    /// The request as the failing tests send it.
    static func performed(_ element: NSObject) -> Bool {
        let kind = NSClassFromString("NSAccessibilityAttributeAccessorInfo") as! NSObject.Type
        let accessor = kind.init(), set = NSSelectorFromString("setSetter:"), typed = NSSelectorFromString("setReturnType:")
        accessor.perform(NSSelectorFromString("setAttribute:"), with: "AXFocused")
        unsafeBitCast(accessor.method(for: set)!, to: (@convention(c) (NSObject, Selector, Selector) -> Void).self)(accessor, set, #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)))
        unsafeBitCast(accessor.method(for: typed)!, to: (@convention(c) (NSObject, Selector, Int) -> Void).self)(accessor, typed, 1)
        let value: Any = true
        accessor.perform(#selector(RemoteLayerAttributeAccessorMethods.setAttributeValue(for:withValue:)), with: element, with: value)
        return true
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
        return ((responder as? NSTextView)?.delegate as? NSTextField)?.placeholderString ?? "\(type(of: responder))"
    }

    static func fields(in view: NSView) -> [NSTextField] {
        let made: [NSTextField] = [Field(string: ""), Field(string: ""), NSTextField(string: ""), NSTextField(string: "")]
        for (n, field) in made.enumerated() {
            field.placeholderString = ["first", "second", "plain first", "plain second"][n]
            field.frame = NSRect(x: 0, y: 40 * n, width: 100, height: 24)
            view.addSubview(field)
        }
        return made
    }

    static func tell(_ step: String, _ window: NSWindow, _ fields: [NSTextField]) {
        _ = watching
        for (kind, from, to) in [("subclass", fields[0], fields[1]), ("NSTextField", fields[2], fields[3])] {
            for (way, ask) in [("called", request), ("performed", performed)] {
                let start = window.makeFirstResponder(from), before = who(window)
                calls = []
                let done = ask(to.cell!)
                let moved = who(window) == to.placeholderString
                print("STEP \(step), \(kind), \(way): \(moved ? "MOVED" : "STAYED") from \(before) (\(start)) to \(who(window)), answered \(done), class \(NSStringFromClass(object_getClass(NSApp)!)), app key window \(NSApp.keyWindow.map { "\(type(of: $0))" } ?? "none")")
                if !moved || step.hasPrefix("0") { for call in calls where call.hasPrefix("MAKE") { print("STEP      \(call)") } }
            }
        }
    }

    static func plain() -> (NSWindow, [NSTextField]) {
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let made = fields(in: window.contentView!)
        window.orderBack(nil)
        return (window, made)
    }

    @Test func steps() async throws {
        _ = NSApplication.shared
        let (window, made) = Self.plain()
        func tell(_ step: String) { Self.tell(step, window, made) }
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
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)), inside = Self.fields(in: content)
        let pane = try RemoteLayerAccessibilityHostTests.Pane(content)
        try await pane.until { pane.surface != nil }
        tell("6 a pane open, plain window")
        Self.tell("6 a pane open, in the pane", try #require(pane.surface?.window), inside)
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        tell("7 offered, plain window")
        Self.tell("7 offered, in the pane", try #require(pane.surface?.window), inside)
        // The same requests from a turn of the run loop's own, not in this task.
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            RunLoop.main.add(Timer(timeInterval: 0.05, repeats: false) { _ in MainActor.assumeIsolated {
                tell("8 from a timer, plain window")
                if let shown = pane.surface?.window { Self.tell("8 from a timer, in the pane", shown, inside) }
                done.resume()
            } }, forMode: .common)
        }
        pane.close()
        window.close()
    }
}

@MainActor @Suite("Scratch adopt first", .serialized) struct FocusAdoptFirstTests {
    typealias Steps = FocusStepsScratchTests
    /// The application is the SDK's before anything edits a field or observes it.
    @Test func adoptFirst() async throws {
        print("STEP adopted \(RemoteLayerApplication.adopt(.shared))")
        let (window, made) = Steps.plain()
        Steps.tell("0 adopted first", window, made)
        RemoteLayerScrolling.useMainThreadScrolling()
        RemoteLayerAccessibility.enableClientAccessibility(NSApp)
        Steps.tell("1 scrolling, client accessibility", window, made)
        print("STEP serve \(RemoteLayerRemoteElement.serveRemotely())")
        Steps.tell("2 remote app", window, made)
        print("STEP listening \(RemoteLayerAccessibilityRequests.listening)")
        Steps.tell("3 listener", window, made)
        try await Steps.pane("4", beside: (window, made))
        window.close()
    }
}

@MainActor @Suite("Scratch pane first", .serialized) struct FocusPaneFirstTests {
    @Test func paneFirst() async throws { try await FocusStepsScratchTests.pane("0", beside: nil) }
}

extension FocusStepsScratchTests {
    static func pane(_ step: String, beside plain: (NSWindow, [NSTextField])?) async throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)), inside = fields(in: content)
        let pane = try RemoteLayerAccessibilityHostTests.Pane(content)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let shown = try #require(pane.surface?.window)
        tell("\(step) pane open, in it", shown, inside)
        if let plain { tell("\(step) pane open, plain window", plain.0, plain.1) }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        tell("\(step) pane offered, in it", shown, inside)
        if let plain { tell("\(step) pane offered, plain window", plain.0, plain.1) }
        try await Task.sleep(for: .milliseconds(500))
        tell("\(step) later, in it", shown, inside)
    }
}

/// The failing unit test, one difference at a time, new fields each time.
@MainActor enum FocusVary {
    typealias Steps = FocusStepsScratchTests
    struct Change: OptionSet { let rawValue: Int
        static let placeholders = Change(rawValue: 1), sized = Change(rawValue: 2), four = Change(rawValue: 4), subclass = Change(rawValue: 8),
                   called = Change(rawValue: 16), direct = Change(rawValue: 32), field = Change(rawValue: 64), warm = Change(rawValue: 128)
    }

    static func fields(_ change: Change) -> (NSView, NSTextField, NSTextField) {
        let content = change.contains(.sized) ? NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)) : NSView()
        func field(_ name: String, _ y: Int) -> NSTextField {
            let field = change.contains(.subclass) ? Steps.Field(string: "") : NSTextField(string: "")
            if change.contains(.placeholders) { field.placeholderString = name }
            field.frame = NSRect(x: 0, y: y, width: 100, height: 24)
            content.addSubview(field)
            return field
        }
        let first = field("first", 0), second = field("second", 40)
        if change.contains(.four) { _ = field("third", 80); _ = field("fourth", 120) }
        return (content, first, second)
    }

    static func ask(_ name: String, _ change: Change, _ window: NSWindow, _ first: NSTextField, _ second: NSTextField) {
        func who() -> String {
            guard let delegate = (window.firstResponder as? NSTextView)?.delegate as? NSTextField else { return window.firstResponder.map { "\(type(of: $0))" } ?? "nobody" }
            return delegate === first ? "first" : delegate === second ? "second" : "another"
        }
        if change.contains(.warm) { window.makeFirstResponder(second) }
        let start = window.makeFirstResponder(first), before = who(), target: NSObject = change.contains(.field) ? second : second.cell!
        Steps.calls = []
        if change.contains(.direct) { target.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXFocused") }
        else if change.contains(.called) { _ = Steps.request(target) } else { _ = Steps.performed(target) }
        print("VARY \(name): \(who() == "second" ? "MOVED" : "STAYED") \(before) (\(start)) -> \(who()); second has an editor \(second.currentEditor() != nil), first \(first.currentEditor() != nil); enabled \(second.isEnabled) accepts \(second.acceptsFirstResponder) hidden \(second.isHiddenOrHasHiddenAncestor) visible \(window.isVisible) onscreen \(window.occlusionState.contains(.visible))")
        for call in Steps.calls { print("VARY      \(call.prefix(700))") }
    }

    static let changes: [(String, Change)] = [("as the test", []), ("as the test again", []), ("warm", .warm), ("placeholders", .placeholders), ("sized", .sized),
        ("four", .four), ("subclass", .subclass), ("called", .called), ("direct", .direct), ("the field itself", .field), ("all", [.placeholders, .sized, .four, .called])]
}

@MainActor @Suite("Scratch vary in the pane", .serialized) struct FocusVaryPaneTests {
    @Test func vary() async throws {
        print("VARY macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        for watched in [false, true] {
            if watched { _ = FocusStepsScratchTests.watching; print("VARY now watching") }
            for (name, change) in FocusVary.changes {
                let (content, first, second) = FocusVary.fields(change)
                let pane = try RemoteLayerAccessibilityHostTests.Pane(content)
                try await pane.until { pane.surface != nil }
                try pane.offer()
                try await pane.until { !pane.elements.isEmpty }
                FocusVary.ask(name, change, try #require(pane.surface?.window), first, second)
                pane.close()
            }
        }
    }
}

@MainActor @Suite("Scratch vary in a window", .serialized) struct FocusVaryWindowTests {
    /// None of the SDK: a plain application and window.
    @Test func vary() async throws {
        _ = NSApplication.shared
        print("VARY macOS \(ProcessInfo.processInfo.operatingSystemVersionString), plain")
        for ordered in [true, false] { for (name, change) in FocusVary.changes {
            let (content, first, second) = FocusVary.fields(change)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView?.addSubview(content)
            if ordered { window.orderBack(nil) }
            FocusVary.ask("\(name), ordered \(ordered)", change, window, first, second)
            window.close()
        } }
    }
}

/// One process each: what came before its first focus request.
@MainActor enum FocusFirst {
    static func plain(_ name: String) {
        let (content, first, second) = FocusVary.fields([])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView?.addSubview(content)
        window.orderBack(nil)
        ask("\(name), plain window", window, first, second)
        window.close()
    }

    static func ask(_ name: String, _ window: NSWindow, _ first: NSTextField, _ second: NSTextField) {
        for turn in 1...2 { FocusVary.ask("\(name), request \(turn)", [], window, first, second) }
        let settable = NSSelectorFromString("accessibilityIsAttributeSettable:"), names = NSSelectorFromString("accessibilityAttributeNames")
        for (which, object) in [("field", second as NSObject), ("cell", second.cell! as NSObject)] {
            let can = unsafeBitCast(object.method(for: settable)!, to: (@convention(c) (NSObject, Selector, NSString) -> Bool).self)(object, settable, "AXFocused")
            let listed = (object.perform(names)?.takeUnretainedValue() as? [String])?.contains("AXFocused") ?? false
            print("VARY      \(which): AXFocused settable \(can), listed \(listed)")
        }
    }

    static func pane(_ name: String, before: Bool) async throws {
        let (content, first, second) = FocusVary.fields([])
        let pane = try RemoteLayerAccessibilityHostTests.Pane(content)
        try await pane.until { pane.surface != nil }
        let window = try #require(pane.surface?.window)
        if before { ask("\(name), before the offer", window, first, second) }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        ask("\(name), offered", window, first, second)
        pane.close()
    }

    static func say(_ name: String) { print("VARY CASE \(name), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)") }
}

@MainActor @Suite("Scratch first Nothing", .serialized) struct FocusFirstNothingTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Nothing")
        
        FocusFirst.plain("Nothing")
        try await FocusFirst.pane("Nothing, then a pane", before: false)
    }
}

@MainActor @Suite("Scratch first Adopt", .serialized) struct FocusFirstAdoptTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Adopt")
        RemoteLayerApplication.adopt(.shared)
        FocusFirst.plain("Adopt")
        try await FocusFirst.pane("Adopt, then a pane", before: false)
    }
}

@MainActor @Suite("Scratch first Client", .serialized) struct FocusFirstClientTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Client")
        RemoteLayerAccessibility.enableClientAccessibility(NSApp)
        FocusFirst.plain("Client")
        try await FocusFirst.pane("Client, then a pane", before: false)
    }
}

@MainActor @Suite("Scratch first Remote", .serialized) struct FocusFirstRemoteTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Remote")
        _ = RemoteLayerRemoteElement.serveRemotely()
        FocusFirst.plain("Remote")
        try await FocusFirst.pane("Remote, then a pane", before: false)
    }
}

@MainActor @Suite("Scratch first Listener", .serialized) struct FocusFirstListenerTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Listener")
        _ = RemoteLayerAccessibilityRequests.listening
        FocusFirst.plain("Listener")
        try await FocusFirst.pane("Listener, then a pane", before: false)
    }
}

@MainActor @Suite("Scratch first Both", .serialized) struct FocusFirstBothTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Both")
        _ = RemoteLayerAccessibilityRequests.listening; _ = RemoteLayerRemoteElement.serveRemotely()
        FocusFirst.plain("Both")
        try await FocusFirst.pane("Both, then a pane", before: false)
    }
}

@MainActor @Suite("Scratch first Offered", .serialized) struct FocusFirstOfferedTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Offered")
        
        try await FocusFirst.pane("Offered", before: false)
        FocusFirst.plain("Offered, after the pane")
    }
}

@MainActor @Suite("Scratch first Opened", .serialized) struct FocusFirstOpenedTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Opened")
        
        try await FocusFirst.pane("Opened", before: true)
        FocusFirst.plain("Opened, after the pane")
    }
}

@MainActor @Suite("Scratch first Warmed", .serialized) struct FocusFirstWarmedTests {
    @Test func first() async throws {
        _ = NSApplication.shared
        FocusFirst.say("Warmed")
        FocusFirst.plain("Warmed")
        try await FocusFirst.pane("Warmed", before: false)
        FocusFirst.plain("Warmed, after the pane")
    }
}
