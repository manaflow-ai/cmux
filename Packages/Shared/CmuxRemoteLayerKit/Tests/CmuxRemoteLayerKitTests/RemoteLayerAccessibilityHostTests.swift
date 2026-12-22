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
            _ = NSApplication.shared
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

        func offer(parent: Data? = nil) throws {
            let pane = try #require(parent ?? RemoteLayerRemoteElement.token(for: view))
            host?.send(.surface(id: "a", message: .accessibilityHost(.init(parent: pane, window: try #require(RemoteLayerRemoteElement.token(for: window))))))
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
        try await pane.until { pane.focusAsked == 1 }
        // The pane has the keyboard: there is nothing to ask for.
        pane.host?.send(.surface(id: "a", message: .focus(.init(focused: true))))
        try await pane.until { pane.surface?.window.hostFocused == true }
        try set("AXFocused", setter, to: true, on: cell)
        try set("AXFocused", setter, to: false, on: cell)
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

    /// Counts what each press did to the app, which changes its view each time, as most buttons do.
    @MainActor final class Presses: NSObject {
        var count = 0
        weak var surface: RemoteLayerSurface?
        @objc func pressed(_ sender: NSButton) {
            count += 1
            sender.title = "Pressed \(count)"
            surface?.contentDidChange()
        }
    }

    /// A press by an assistive app, in a run loop of its own. AppKit stops the main run loop after a press; the test
    /// runner's `main` then exits with 0, so the tests after it never run and nothing says so. The main run loop
    /// starts it, not the main queue: work queued during a press runs before the answer, as in a helper.
    @MainActor final class Press: NSObject {
        private let element: AXUIElement
        private var code: AXError?
        private var done: CheckedContinuation<AXError, Never>?
        private var queueRan = false
        private(set) var queueRanBeforeAnswer = false

        init(_ element: AXUIElement) { self.element = element }

        func answer() async -> AXError {
            await withCheckedContinuation {
                done = $0
                perform(#selector(loop), with: nil, afterDelay: 0)
            }
        }

        @objc private func loop() {
            perform(#selector(press), with: nil, afterDelay: 0)
            while code == nil { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 1)) }
            done?.resume(returning: code ?? .failure)
        }

        @objc private func press() {
            Task { queueRan = true }
            code = AXUIElementPerformAction(element, "AXPress" as CFString)
            queueRanBeforeAnswer = queueRan
        }
    }

    /// The element of this process with `identifier`, as an assistive app holds it. A process may ask itself without
    /// the accessibility permission, and from the main thread it gets the codes another process gets. AppKit serves an
    /// app's elements only once it has launched, which a test's process otherwise never does.
    private func client(_ identifier: String) -> AXUIElement? {
        NSApp.finishLaunching()
        func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        func find(_ element: AXUIElement, _ depth: Int) -> AXUIElement? {
            if read(element, "AXIdentifier") as? String == identifier { return element }
            guard depth < 20 else { return nil }
            return (read(element, "AXChildren") as? [AXUIElement] ?? []).lazy.compactMap { find($0, depth + 1) }.first
        }
        let windows = read(AXUIElementCreateApplication(getpid()), "AXWindows") as? [AXUIElement] ?? []
        return windows.lazy.compactMap { find($0, 0) }.first
    }

    /// A press worked and was reported as failed, because the helper read its tree while AppKit waited out the press;
    /// a client that believes the report presses again, and a checkbox went on and off (CuaDriver, 2026-12-22).
    /// Needs a display: a window is one of the app's only on a screen.
    @Test(.enabled("needs a display") { await MainActor.run { !NSScreen.screens.isEmpty } }, arguments: ["button", "checkbox"])
    func aPressAnswersThatItWorkedAndIsDoneOnce(_ kind: String) async throws {
        let presses = Presses()
        let button = kind == "button" ? NSButton(title: "Press Me", target: presses, action: #selector(Presses.pressed))
            : NSButton(checkboxWithTitle: "Check", target: presses, action: #selector(Presses.pressed))
        button.setAccessibilityIdentifier("pressed.\(kind)")
        let pane = try Pane(button)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let surface = try #require(pane.surface)
        surface.pause(false)
        presses.surface = surface
        func trees() -> Int { pane.messages.filter { if case .surface(_, .accessibilityTree) = $0 { true } else { false } }.count }
        for press in 1...3 {
            surface.accessibilitySent = nil  // the tree may go at once: nothing but the press holds it back
            let element = try #require(client("pressed.\(kind)")), before = trees()
            let pressing = Press(element)
            #expect(await pressing.answer().rawValue == AXError.success.rawValue)
            #expect(presses.count == press)
            #expect(pressing.queueRanBeforeAnswer, "else the tree could not have been read during the press")
            try await pane.until { trees() > before }  // the change still reaches cmux, after the answer
        }
    }

    /// The same for a client's focus request, which waits for cmux's keyboard.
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
