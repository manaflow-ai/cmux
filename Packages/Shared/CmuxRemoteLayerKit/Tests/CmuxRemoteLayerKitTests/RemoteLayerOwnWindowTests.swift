import AppKit
@testable import CmuxRemoteLayerKit
@testable import CmuxRemoteLayerWire
import SwiftUI
import Testing

/// An assistive app aimed at the helper itself, not at cmux. The helper's elements say they are in cmux's window, so a
/// tool that works in the helper's took them for another window's: Cua Driver 0.40.2 and agent-desktop read the window
/// and pressed nothing in it (2026-12-22). In the helper's own window every element is in that window.
@MainActor @Suite("The helper's own window for an assistive app", .serialized)
struct RemoteLayerOwnWindowTests {
    typealias Pane = RemoteLayerAccessibilityHostTests.Pane

    final class Model: ObservableObject {
        @Published var text = ""
        var pressed: [String] = []
    }

    struct Content: View {
        @ObservedObject var model: Model
        var body: some View {
            VStack {
                Button("Save") { model.pressed.append("Save") }
                Toggle("Flag", isOn: Binding(get: { false }, set: { _ in model.pressed.append("Flag") })).toggleStyle(.checkbox)
                TextField("Name", text: $model.text)
                List(0..<3, id: \.self) { row in Button("Row \(row)") { model.pressed.append("Row \(row)") } }
            }
        }
    }

    final class Table: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        func numberOfRows(in tableView: NSTableView) -> Int { 5 }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? { NSTextField(labelWithString: "Row \(row)") }
    }

    /// What AppKit asks an element for an assistive app that reads `name`.
    private func read(_ name: String, of element: NSObject) -> Any? {
        let selector = NSSelectorFromString("_accessibilityValueForAttribute:clientError:")
        guard element.responds(to: selector), let method = element.method(for: selector) else { return nil }
        typealias Read = @convention(c) (NSObject, Selector, NSString, UnsafeMutablePointer<Int32>?) -> Unmanaged<AnyObject>?
        return unsafeBitCast(method, to: Read.self)(element, selector, name as NSString, nil)?.takeUnretainedValue()
    }

    private func number(of element: NSObject) -> Int? {
        let selector = NSSelectorFromString("accessibilityWindowNumber")
        guard element.responds(to: selector), let method = element.method(for: selector) else { return nil }
        return unsafeBitCast(method, to: (@convention(c) (NSObject, Selector) -> Int).self)(element, selector)
    }

    private func children(of element: NSObject) -> [NSObject] { read("AXChildren", of: element) as? [NSObject] ?? [] }

    private func all(below element: NSObject) -> [NSObject] { children(of: element).flatMap { [$0] + all(below: $0) } }

    private func named(_ name: String, in elements: [NSObject]) -> NSObject? {
        elements.first { element in ["AXTitle", "AXDescription"].contains { read($0, of: element) as? String == name } }
    }

    private func open(_ content: NSView) async throws -> (pane: Pane, window: NSWindow) {
        let pane = try Pane(content)
        try await pane.until { pane.surface != nil }
        RemoteLayerAccessibility.enableClientAccessibility(NSApplication.shared)
        try pane.offer(windowNumber: 91_006)
        try await pane.until { !pane.elements.isEmpty }
        return (pane, try #require(pane.surface).window)
    }

    @Test func everythingInItIsInItAndWorks() async throws {
        let model = Model(), content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let shown = NSHostingView(rootView: Content(model: model))
        shown.frame = NSRect(x: 0, y: 40, width: 300, height: 260)
        let check = NSButton(checkboxWithTitle: "Kit", target: nil, action: nil)
        check.frame = NSRect(x: 0, y: 0, width: 100, height: 30)
        content.addSubview(shown)
        content.addSubview(check)
        let (pane, window) = try await open(content)
        defer { pane.close() }
        try await pane.until { named("Row 2", in: all(below: window)) != nil }

        let own = all(below: window)
        for element in own {
            #expect(read("AXWindow", of: element) as? NSObject === window, "\(read("AXRole", of: element) ?? "?")")
            #expect(number(of: element) == window.windowNumber)
            var top: NSObject? = element
            for _ in 0..<64 where top !== window { top = top.flatMap { read("AXParent", of: $0) as? NSObject } }
            #expect(top === window)
        }
        for name in ["Save", "Flag", "Row 2", "Kit"] {
            let element = try #require(named(name, in: own), "\(name)")
            _ = element.perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        try await pane.until { model.pressed.count == 3 }
        #expect(Set(model.pressed) == ["Save", "Flag", "Row 2"] && check.state == .on)

        // A client that keeps an element finds it again, and cmux's way in still leads to cmux's window.
        let save = try #require(named("Save", in: own))
        #expect(named("Save", in: all(below: window)) === save)
        let stage = try #require(pane.surface).stage
        let cmuxs = all(below: stage)
        #expect(cmuxs.count == own.count - 1, "the same elements, and the stage above them")
        #expect(cmuxs.allSatisfy { read("AXWindow", of: $0) as? NSObject !== window })
        #expect(number(of: stage) == 91_006)
    }

    @Test func settingAnAttributeReachesTheRealElement() async throws {
        let field = NSTextField(string: "old"), typed = RemoteLayerAccessibilityHostTests.Typed(), content = NSView()
        field.delegate = typed
        content.addSubview(field)
        let (pane, window) = try await open(content)
        defer { pane.close() }
        let element = try #require(all(below: window).first { read("AXRole", of: $0) as? String == "AXTextField" })
        try RemoteLayerAccessibilityHostTests.set("AXValue", #selector(NSAccessibilityProtocol.setAccessibilityValue(_:)), to: "new", on: element)
        #expect(field.stringValue == "new" && typed.texts == ["new"])
        try RemoteLayerAccessibilityHostTests.set("AXFocused", #selector(NSAccessibilityProtocol.setAccessibilityFocused(_:)), to: true, on: element)
        try await pane.until { pane.focusAsked == 1 }

        // The element with the keyboard is the window's for a client, and the real one for AppKit.
        pane.host?.send(.surface(id: "a", message: .focus(.init(focused: true))))
        try await pane.until { pane.surface?.window.hostFocused == true }
        let focused = try #require(read("AXFocusedUIElement", of: NSApplication.shared) as? NSObject)
        #expect(read("AXWindow", of: focused) as? NSObject === window)
        #expect(read("AXFocused", of: focused) as? Bool == true)
    }

    @Test func aTablesRowsAreFoundByPlaceAndSelected() async throws {
        let table = NSTableView(), rows = Table(), scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        table.addTableColumn(NSTableColumn(identifier: .init("a")))
        table.dataSource = rows
        table.delegate = rows
        scroll.documentView = table
        let (pane, window) = try await open(scroll)
        defer { pane.close() }
        let element = try #require(all(below: window).first { read("AXRole", of: $0) as? String == "AXTable" })
        let shown = try #require(read("AXRows", of: element) as? [NSObject])
        try #require(shown.count == 5)
        #expect(element.accessibilityIndex(ofChild: shown[3]) == children(of: element).firstIndex(of: shown[3]))
        #expect(read("AXWindow", of: shown[3]) as? NSObject === window)
        try RemoteLayerAccessibilityHostTests.set("AXSelectedRows", #selector(NSAccessibilityProtocol.setAccessibilitySelectedRows(_:)), to: [shown[3]], on: element)
        #expect(table.selectedRow == 3)
        #expect(read("AXSelectedRows", of: element) as? [NSObject] == [shown[3]])
    }

    /// Before cmux shows the helper's elements, and for an older cmux, nothing stands between: they are the window's.
    @Test func withoutCmuxTheElementsAreTheWindowsAlready() async throws {
        let button = NSButton(title: "Add", target: nil, action: nil)
        let pane = try Pane(button)
        defer { pane.close() }
        try await pane.until { pane.surface != nil }
        let window = try #require(pane.surface).window
        #expect(all(below: window).contains { $0 === button.cell })
        try pane.offer()
        try await pane.until { !pane.elements.isEmpty }
        #expect(!all(below: window).contains { $0 === button.cell })
    }
}
