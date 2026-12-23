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
            _ = ExitTrace.on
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
    static func set(_ attribute: String, _ setter: Selector, to value: Any, on element: NSObject) throws {
        let kind = try #require(NSClassFromString("NSAccessibilityAttributeAccessorInfo") as? NSObject.Type)
        let accessor = kind.init()
        accessor.perform(NSSelectorFromString("setAttribute:"), with: attribute)
        let name = NSSelectorFromString("setSetter:")
        unsafeBitCast(try #require(accessor.method(for: name)), to: (@convention(c) (NSObject, Selector, Selector) -> Void).self)(accessor, name, setter)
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

    /// The window number a client gets for `element`: AppKit asks it, then each parent, until one answers.
    private func windowNumber(of element: NSObject) -> Int? {
        let selector = NSSelectorFromString("accessibilityWindowNumber")
        var next: NSObject? = element
        while let object = next {
            if object.responds(to: selector), let method = object.method(for: selector) {
                return unsafeBitCast(method, to: (@convention(c) (NSObject, Selector) -> Int).self)(object, selector)
            }
            next = (object as? any NSAccessibilityProtocol)?.accessibilityParent() as? NSObject
        }
        return nil
    }

    /// A computer-use tool finds an element's window by number. It got the helper's hidden window, took the elements for
    /// another window's, and pressed a tab of cmux in place of a checkbox (Peekaboo 4.11.0, 2026-12-22). The helper's own
    /// window keeps its own number: with cmux's, a tool aimed at the helper found no window of it and could read and
    /// press nothing (cua-driver 0.40.2, 2026-12-22).
    @Test func anElementIsInCmuxsWindowByNumber() async throws {
        let button = NSButton(title: "Add", target: nil, action: nil)
        let pane = try Pane(button)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let window = try #require(pane.surface).window
        try #require(NSWindow.instancesRespond(to: NSSelectorFromString("accessibilityWindowNumber")), "this macOS has the method AppKit answers a client with")
        #expect(windowNumber(of: button) == window.windowNumber)
        #expect(windowNumber(of: window) == window.windowNumber)
        try pane.offer(windowNumber: 91_006)
        try await pane.until { !pane.elements.isEmpty }
        #expect(windowNumber(of: button) == 91_006)
        #expect(windowNumber(of: window) == window.windowNumber, "a tool aimed at the helper finds its window")
        try pane.offer()
        try await pane.until { pane.elements.count == 2 }
        #expect(windowNumber(of: button) == window.windowNumber, "an older cmux names no number")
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
        try Self.set("AXFocused", setter, to: true, on: cell)
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        #expect(pane.focusAsked == 0)
        try Self.set("AXFocused", setter, to: true, on: cell)
        try await pane.until { pane.focusAsked > 0 }
        #expect(pane.focusAsked == 1)
        // The pane has the keyboard: there is nothing to ask for.
        pane.host?.send(.surface(id: "a", message: .focus(.init(focused: true))))
        try await pane.until { pane.surface?.window.hostFocused == true }
        try Self.set("AXFocused", setter, to: true, on: cell)
        try Self.set("AXFocused", setter, to: false, on: cell)
        pane.host?.send(.surface(id: "a", message: .ping(.init(seq: 9))))
        try await pane.until { pane.messages.contains(.surface(id: "a", message: .ack(.init(seq: 9)))) }
        #expect(pane.focusAsked == 1)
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
        element.pass = { inner in
            passed += 1
            #expect(throws: Never.self) { try Self.set("AXFocused", setter, to: true, on: inner) }
        }
        try Self.set("AXFocused", setter, to: true, on: element)  // cmux does not answer here: the whole wait
        pane.host?.send(.surface(id: "a", message: .ping(.init(seq: 7))))
        try await pane.until { pane.messages.contains(.surface(id: "a", message: .ack(.init(seq: 7)))) }
        #expect(passed == 1 && pane.focusAsked == 1)
        // The next request is one of its own.
        try Self.set("AXFocused", setter, to: true, on: element)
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
        try Self.set("AXFocused", #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)), to: true, on: element)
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
        try Self.set("AXValue", #selector(NSAccessibilityProtocol.setAccessibilityValue(_:)), to: "from outside", on: try #require(field.cell))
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
        try Self.set("AXValue", #selector(NSAccessibilityProtocol.setAccessibilityValue(_:)), to: "from outside", on: try #require(shown.cell))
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
