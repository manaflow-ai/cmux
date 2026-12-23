import AppKit
@testable import CmuxRemoteLayerKit
@testable import CmuxRemoteLayerWire
import Darwin
import SwiftUI
import Testing

/// The helper's own elements in cmux's accessibility tree: an assistive app goes from the pane into the helper's
/// process, so it gets what it would get from the app on its own. A copy of the tree had only what the copy carried:
/// text fields took no value, and selections, text ranges and custom actions were missing (2026-12-21).
@MainActor @Suite("The helper's elements stand in cmux's tree", .serialized)
struct RemoteLayerAccessibilityHostTests {
    typealias Message = RemoteLayerMessage

    @MainActor final class Typed: NSObject, NSTextFieldDelegate {
        var texts: [String] = []
        func controlTextDidChange(_ notification: Notification) { texts.append((notification.object as? NSTextField)?.stringValue ?? "") }
    }

    /// A pane's helper and cmux's end of its socket, both in this process, so each side's tokens name it.
    @MainActor final class Pane {
        let helper: RemoteLayerHelper
        var host: RemoteLayerMainChannel?
        var messages: [Message] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.borderless], backing: .buffered, defer: true)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        var surface: RemoteLayerSurface? { helper.surfaces["a"] }

        init(_ content: NSView) throws {
            RemoteLayerApplication.adopt(.shared)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(view)
            helper = RemoteLayerHelper(name: "test") { _, _ in RemoteLayerSurface(view: content) }
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            host = RemoteLayerMainChannel(fd: pair[1], label: "host-test", onMessage: { [weak self] in self?.messages.append($0) }, onClose: { _ in })
            helper.connect(fd: pair[0], exitWhenClosed: false)
            let rect = Message.Geometry(width: 300, height: 200, screenX: 0, screenY: 0, scale: 2)
            let look = Message.Appearance(dark: true, background: "#111111", foreground: "#eeeeee", accent: "#aa1177")
            host?.send(.hello(.init(version: 1, geometry: rect, appearance: look, focused: false, active: false)))
            host?.send(.surfaceOpen(.init(id: "a", geometry: rect, appearance: look, focus: .init(focused: false), args: [])))
        }

        func offer(parent: Data? = nil, windowNumber: Int? = nil) throws {
            let pane = try #require(parent ?? RemoteLayerRemoteElement.token(for: view))
            host?.send(.surface(id: "a", message: .accessibilityHost(.init(parent: pane, window: try #require(RemoteLayerRemoteElement.token(for: window)),
                                                                               windowNumber: windowNumber))))
        }

        var elements: [Data] {
            messages.compactMap { if case .surface(_, .accessibilityElement(let element)) = $0 { element.token } else { nil } }
        }

        var focusAsked: Int { messages.filter { $0 == .surface(id: "a", message: .accessibilityFocus) }.count }

        func until(_ condition: @MainActor () -> Bool) async throws {
            let limit = ContinuousClock.now + .seconds(5)
            while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) } // test: bounded wait for the socket
            try #require(condition())
        }

        func close() { host?.close(); window.close() }
    }

    /// An assistive app's request to set `attribute`, as AppKit carries it out.
    private func set(_ attribute: String, _ setter: Selector, to value: Any, on element: NSObject) throws {
        let kind = try #require(NSClassFromString("NSAccessibilityAttributeAccessorInfo") as? NSObject.Type)
        let accessor = kind.init()
        accessor.perform(NSSelectorFromString("setAttribute:"), with: attribute)
        let name = NSSelectorFromString("setSetter:")
        unsafeBitCast(try #require(accessor.method(for: name)), to: (@convention(c) (NSObject, Selector, Selector) -> Void).self)(accessor, name, setter)
        if value is Bool {  // else AppKit hands the setter the number object's address for a BOOL
            let typed = NSSelectorFromString("setReturnType:")
            unsafeBitCast(try #require(accessor.method(for: typed)), to: (@convention(c) (NSObject, Selector, Int) -> Void).self)(accessor, typed, 1)
        }
        accessor.perform(#selector(RemoteLayerAttributeAccessorMethods.setAttributeValue(for:withValue:)), with: element, with: value)
    }

    @Test func thePaneIsTheParentOfTheViewsElement() async throws {
        let button = NSButton(title: "Add", target: nil, action: nil)
        let pane = try Pane(button)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let stage = try #require(pane.surface?.stage)
        #expect(!stage.isAccessibilityElement())
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        #expect(stage.isAccessibilityElement() && stage.accessibilityRole() == .group)
        #expect(stage.accessibilityParent() as? NSObject === stage.host?.object)
        #expect(RemoteLayerRemoteElement(token: pane.elements[0], of: getpid()) != nil)
        // cmux's copy of the tree stays the app's own elements: the pane's view is not one of them.
        let tree = RemoteLayerAccessibility(window: try #require(pane.surface?.window)).snapshot()
        #expect(tree.map(\.role) == ["AXButton"])
        // Closing the pane takes the helper's elements out of cmux's tree.
        let surface = try #require(pane.surface)
        pane.host?.send(.surfaceClose(.init(id: "a")))
        try await pane.until { pane.surface == nil }
        #expect(surface.stage.host == nil && !stage.isAccessibilityElement())
    }

    /// An assistive app reads an app whose window is covered or on another desktop. A pane there answered with nothing:
    /// its view is hidden so that it does not draw, and AppKit leaves out what is in a hidden view (2026-12-22).
    @Test func aCoveredPaneIsReadLikeACoveredApp() async throws {
        let pane = try Pane(NSButton(title: "Add", target: nil, action: nil))
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let surface = try #require(pane.surface), stage = surface.stage
        func move(to x: Double, seq: UInt64) async throws {
            pane.host?.send(.surface(id: "a", message: .geometry(.init(width: 300, height: 200, screenX: x, screenY: 0, scale: 2))))
            pane.host?.send(.surface(id: "a", message: .ping(.init(seq: seq))))
            try await pane.until { pane.messages.contains(.surface(id: "a", message: .ack(.init(seq: seq)))) }
        }
        surface.pause(true)
        _ = stage.accessibilityChildren()
        #expect(stage.isHidden, "nobody reads a pane cmux has not taken in")
        let place = stage.accessibilityFrame().minX
        try await move(to: 40, seq: 1)
        #expect(stage.accessibilityFrame().minX == place)
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        #expect(stage.isHidden)
        #expect(stage.accessibilityChildren()?.count == 1 && !stage.isHidden && surface.drawingPaused)
        try await move(to: 70, seq: 2)
        #expect(stage.accessibilityFrame().minX == place + 70)
        surface.pause(false)
        surface.pause(true)
        #expect(stage.isHidden, "seen and hidden again: it waits for the next reader")
    }

    /// An open menu is a tracking loop, and its items are in the tree only while it is open. cmux's copy got no tree
    /// then, so a client that opened a menu through the copy found nothing in it (2026-12-22). Once cmux has the
    /// helper's own elements AppKit may be answering a client in that loop, and the tree waits for its end.
    @Test func theCopyFollowsAnOpenMenuUnlessCmuxHasTheElements() async throws {
        let content = NSView()
        let pane = try Pane(content)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let surface = try #require(pane.surface)
        func shows(_ title: String) -> Bool {
            pane.messages.contains {
                if case .surface(_, .accessibilityTree(let tree)) = $0 { tree.nodes.contains { $0.label == title } } else { false }
            }
        }
        func add(_ title: String) { content.addSubview(NSButton(title: title, target: nil, action: nil)); surface.contentChanged() }
        surface.trackingLoops = nil  // the flag is set by hand here; a press in another suite runs a real loop, whose end clears it
        surface.input.tracking = true
        add("first item")
        try await pane.until { shows("first item") }

        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        add("second item")
        try await Task.sleep(for: .milliseconds(400)) // test: proves nothing is sent; the pacing's wait is shorter
        #expect(!shows("second item"))
        surface.input.tracking = false
        surface.contentChanged()
        try await pane.until { shows("second item") }
    }

    /// A computer-use tool finds an element's window by number. It got the helper's hidden window, took the elements for
    /// another window's, and pressed a tab of cmux in place of a checkbox (Peekaboo 4.11.0, 2026-12-22).
    @Test func anElementIsInCmuxsWindowByNumber() async throws {
        let pane = try Pane(NSButton(title: "Add", target: nil, action: nil))
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let window = try #require(pane.surface).window
        func number() -> Int? {
            let selector = NSSelectorFromString("accessibilityWindowNumber")
            guard NSWindow.instancesRespond(to: selector), let method = window.method(for: selector) else { return nil }
            return unsafeBitCast(method, to: (@convention(c) (NSObject, Selector) -> Int).self)(window, selector)
        }
        #expect(number() == window.windowNumber, "this macOS has the method AppKit answers a client with")
        try pane.offer(windowNumber: 91_006)
        try await pane.until { !pane.elements.isEmpty }
        #expect(number() == 91_006)
        try pane.offer()
        try await pane.until { pane.elements.count == 2 }
        #expect(number() == window.windowNumber, "an older cmux names no number")
    }

    /// The same tool leaves out elements that say they are another process's, and pressed the nearest match of cmux's.
    @Test func anElementSaysItIsCmuxs() async throws {
        let pane = try Pane(NSButton(title: "Add", target: nil, action: nil))
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let stage = try #require(pane.surface).stage
        let selector = NSSelectorFromString("accessibilityPresenterProcessIdentifier")
        try #require(stage.responds(to: selector), "this macOS has the method")
        let read = unsafeBitCast(try #require(stage.method(for: selector)), to: (@convention(c) (NSObject, Selector) -> pid_t).self)
        #expect(read(stage, selector) == 0)
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        #expect(read(stage, selector) == getpid(), "cmux's end of the socket is this process here")
        #expect(RemoteLayerRemoteElement(token: try #require(pane.elements.last), of: getpid()) != nil, "cmux still takes it")
    }

    @Test func aParentOfAnotherProcessIsNotTaken() async throws {
        let pane = try Pane(NSView())
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        var foreign = try #require(RemoteLayerRemoteElement.token(for: pane.view))
        foreign[foreign.startIndex] ^= 0xFF
        try pane.offer(parent: foreign)
        pane.host?.send(.surface(id: "a", message: .ping(.init(seq: 3))))
        try await pane.until { pane.messages.contains(.surface(id: "a", message: .ack(.init(seq: 3)))) }
        #expect(pane.elements.isEmpty && pane.surface?.stage.host == nil)
    }

    /// The keys an assistive app types after focusing a field go to cmux: the pane must have its keyboard before the
    /// app hears that the field is focused, or they reach the terminal beside it (Codex Computer Use, 2026-12-21).
    @Test func aFocusedFieldAsksForCmuxsKeyboardFirst() async throws {
        let field = NSTextField(string: "")
        let pane = try Pane(field)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let cell = try #require(field.cell), setter = #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:))
        // Before cmux shows the helper's elements, nothing reaches it from here: cmux's copy asks for itself.
        try set("AXFocused", setter, to: true, on: cell)
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        #expect(pane.focusAsked == 0)
        try set("AXFocused", setter, to: true, on: cell)
        try await pane.until { pane.focusAsked > 0 }
        #expect(pane.focusAsked == 1)
        // The pane has the keyboard: there is nothing to ask for.
        pane.host?.send(.surface(id: "a", message: .focus(.init(focused: true))))
        try await pane.until { pane.surface?.window.hostFocused == true }
        try set("AXFocused", setter, to: true, on: cell)
        try set("AXFocused", setter, to: false, on: cell)
        pane.host?.send(.surface(id: "a", message: .ping(.init(seq: 9))))
        try await pane.until { pane.messages.contains(.surface(id: "a", message: .ack(.init(seq: 9)))) }
        #expect(pane.focusAsked == 1)
    }

    /// An assistive app's own request for the focus, through the accessibility API, for the text field with this
    /// identifier under `token`. It blocks until this process's main thread answers: call it off that thread.
    nonisolated static func askForFocus(under token: Data, field: String) -> AXError? {
        typealias Make = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
        guard let make = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementCreateWithRemoteToken"),
              let root = unsafeBitCast(make, to: Make.self)(token as CFData)?.takeRetainedValue() else { return nil }
        AXUIElementSetMessagingTimeout(root, 3)
        func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        func find(_ element: AXUIElement, _ depth: Int) -> AXUIElement? {
            if read(element, "AXRole") as? String == "AXTextField", read(element, "AXIdentifier") as? String == field { return element }
            guard depth < 8 else { return nil }
            return (read(element, "AXChildren") as? [AXUIElement])?.lazy.compactMap { find($0, depth + 1) }.first
        }
        return find(root, 0).map { AXUIElementSetAttributeValue($0, "AXFocused" as CFString, kCFBooleanTrue) }
    }

    /// Asked as an assistive app asks. The request object's own `setAttributeValue`, which `set` calls, is no stand-in
    /// here: once code in the process has read a text field's label, as opening a pane does, AppKit's cell no longer
    /// passes such a call on to its field, while a request through the API still moves the focus (2026-12-23).
    @Test func aFocusRequestMovesTheFocusFromAnotherField() async throws {
        let content = NSView(), first = NSTextField(string: ""), second = NSTextField(string: "")
        first.frame = NSRect(x: 0, y: 0, width: 100, height: 24)
        second.frame = NSRect(x: 0, y: 40, width: 100, height: 24)
        first.setAccessibilityIdentifier("first")
        second.setAccessibilityIdentifier("second")
        content.addSubview(first)
        content.addSubview(second)
        let pane = try Pane(content)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        let token = try #require(pane.elements.first)
        try #require(pane.surface?.window.makeFirstResponder(first) == true)
        #expect(first.currentEditor() != nil)
        for (name, taker, other) in [("second", second, first), ("first", first, second)] {
            let answer = await Task.detached { Self.askForFocus(under: token, field: name) }.value
            #expect(answer == .success)
            #expect(taker.currentEditor() != nil && other.currentEditor() == nil)
        }
        #expect(pane.focusAsked > 0)
    }

    /// As SwiftUI's elements are: the methods, without declaring `NSAccessibilityProtocol`.
    @MainActor final class Undeclared: NSObject {
        weak var above: NSView?
        @objc func accessibilityRole() -> String { "AXButton" }
        @objc func accessibilityParent() -> Any? { above }
    }

    /// AppKit's cell of a text field: told to take the focus, it has the field take it, in the same request.
    @MainActor final class PassingOn: NSObject {
        weak var field: NSTextField?
        var pass: ((NSTextField) -> Void)?
        @objc func accessibilityRole() -> String { "AXTextField" }
        @objc func accessibilityParent() -> Any? { field }
        @objc func setAccessibilityFocused(_ focused: Bool) { if let field { pass?(field) } }
    }

    /// AppKit carries out one focus request as two, the cell's and the field's. Each asked cmux for its keyboard and
    /// waited 0.3 s for it, so a client whose first ask went unanswered waited twice (2026-12-22).
    @Test func aRequestAppKitPassesOnAsksOnce() async throws {
        let field = NSTextField(string: ""), element = PassingOn(), setter = #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:))
        element.field = field
        let pane = try Pane(field)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        var passed = 0
        element.pass = { [self] inner in
            passed += 1
            #expect(throws: Never.self) { try set("AXFocused", setter, to: true, on: inner) }
        }
        try set("AXFocused", setter, to: true, on: element)  // cmux does not answer here: the whole wait
        pane.host?.send(.surface(id: "a", message: .ping(.init(seq: 7))))
        try await pane.until { pane.messages.contains(.surface(id: "a", message: .ack(.init(seq: 7)))) }
        #expect(passed == 1 && pane.focusAsked == 1)
        // The next request is one of its own.
        try set("AXFocused", setter, to: true, on: element)
        try await pane.until { pane.focusAsked == 2 }
    }

    @Test func aFocusedSwiftUIElementAsksForCmuxsKeyboardToo() async throws {
        let content = NSView(), element = Undeclared()
        element.above = content
        let pane = try Pane(content)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        try set("AXFocused", #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)), to: true, on: element)
        try await pane.until { pane.focusAsked == 1 }
    }

    @Test func aSetTextReachesTheAppAsTypingDoes() async throws {
        let field = NSTextField(string: "old"), typed = Typed()
        field.delegate = typed
        let content = NSView()  // a view of its own: a pane's only view gets the focus when it opens
        content.addSubview(field)
        let pane = try Pane(content)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        try set("AXValue", #selector(NSAccessibilityProtocol.setAccessibilityValue(_:)), to: "from outside", on: try #require(field.cell))
        #expect(field.stringValue == "from outside")
        #expect(typed.texts == ["from outside"])
        #expect(field.currentEditor() == nil && pane.focusAsked == 0, "no focus moves, as in an app of its own")
    }

    @Test func aSetTextReachesASwiftUIBindingWithoutFocus() async throws {
        let model = Bound()
        let pane = try Pane(NSHostingView(rootView: BoundField(model: model)))
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        func field(_ view: NSView) -> NSTextField? { (view as? NSTextField) ?? view.subviews.lazy.compactMap(field).first }
        let shown = try #require(pane.surface.flatMap { field($0.view) })
        try set("AXValue", #selector(NSAccessibilityProtocol.setAccessibilityValue(_:)), to: "from outside", on: try #require(shown.cell))
        try await pane.until { model.text == "from outside" }
        #expect(shown.currentEditor() == nil && pane.focusAsked == 0)
    }

    final class Bound: ObservableObject { @Published var text = "" }
    struct BoundField: View {
        @ObservedObject var model: Bound
        var body: some View { TextField("Name", text: $model.text) }
    }

    /// The helper reads no tree of its own while a client's focus request waits for cmux's keyboard.
    @Test func theTreeWaitsForTheKeyboardAsked() async throws {
        let field = Counting(string: "")
        let pane = try Pane(field)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        let surface = try #require(pane.surface)
        surface.pause(false)
        surface.accessibilitySent = nil
        surface.contentChanged()
        field.reads = 0
        surface.takeHostKeyboard()  // cmux does not answer here: the whole wait
        #expect(field.reads == 0)
        try await pane.until { field.reads > 0 }
    }

    @MainActor final class Belief { var menuOpen: [Bool] = [] }

    /// A tool focused a field while a menu of the helper was open. The wait for cmux's keyboard ran the main run loop in
    /// its default mode, which counts as the menu's end: cmux was told the field takes text (2026-12-23).
    @Test func aMenuCountsAsOpenWhileTheKeyboardIsAsked() async throws {
        let pane = try Pane(NSTextField(string: ""))
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        let surface = try #require(pane.surface), belief = Belief()
        surface.pause(false)
        // From here to the end nothing suspends, so no other suite's loop runs in between.
        RemoteLayerTrackingLoopTests.pass(.eventTracking)  // the menu opened
        let sampler = Timer(timeInterval: 0.01, repeats: true) { _ in
            // main-proof: a timer on the main run loop
            MainActor.assumeIsolated { belief.menuOpen.append(surface.input.tracking) }
        }
        RunLoop.main.add(sampler, forMode: .common)
        // From a timer: the run loop holds back its queued blocks, the menu's end among them, while it carries one out.
        let request = Timer(timeInterval: 0.001, repeats: false) { _ in
            // main-proof: a timer on the main run loop
            MainActor.assumeIsolated { surface.takeHostKeyboard() }  // cmux does not answer here: the whole wait
        }
        RunLoop.main.add(request, forMode: .eventTracking)
        for _ in 0..<20 where request.isValid { RemoteLayerTrackingLoopTests.pass(.eventTracking) }
        sampler.invalidate()
        #expect(belief.menuOpen.count > 5)
        #expect(!belief.menuOpen.contains(false))
        RemoteLayerTrackingLoopTests.pass(.default)  // the menu closed
        #expect(!surface.input.tracking)
    }

    @MainActor final class Counting: NSTextField {
        var reads = 0
        override func accessibilityChildren() -> [Any]? {
            reads += 1
            return super.accessibilityChildren()
        }
    }

    @Test func aPointFindsTheControlUnderIt() async throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let button = NSButton(title: "Add", target: nil, action: nil)
        button.frame = NSRect(x: 20, y: 20, width: 100, height: 30)
        content.addSubview(button)
        let pane = try Pane(content)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        let stage = try #require(pane.surface?.stage), window = try #require(stage.window)
        let inside = window.convertPoint(toScreen: button.convert(NSPoint(x: 50, y: 15), to: nil))
        #expect(stage.accessibilityHitTest(inside) as? NSObject === button.cell)
        let beside = window.convertPoint(toScreen: content.convert(NSPoint(x: 280, y: 180), to: nil))
        #expect(stage.accessibilityHitTest(beside) as? NSObject === stage)
    }
}
