import AppKit
import CmuxRemoteLayerWire
import SwiftUI
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-21: an outside accessibility client (Codex Computer Use) found press, increment and decrement on every
/// element of a helper, plain labels too, no identifiers, and no way to set a text field; and an element's id was its
/// place in the tree, so a held one could press whatever moved there.
@Suite("What a helper's elements take, and doing it", .serialized)
@MainActor
struct RemoteLayerAccessibilityActionTests {
    typealias Node = RemoteLayerMessage.AccessibilityNode

    @MainActor final class Target: NSObject, NSTextFieldDelegate {
        var fired: [String] = []
        var typed: [String] = []
        var then: () -> Void = {}
        @objc func act(_ sender: NSControl) { fired.append(sender.accessibilityIdentifier()); then() }
        func controlTextDidChange(_ notification: Notification) { typed.append((notification.object as? NSTextField)?.stringValue ?? "") }
    }

    /// A view that is a button of its own, as an app draws one.
    final class DrawnButton: NSView {
        var presses = 0
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .button }
        override func accessibilityPerformPress() -> Bool { presses += 1; return true }
    }

    private func window(_ views: [NSView]) -> RemoteLayerWindow {
        let window = RemoteLayerWindow(size: NSSize(width: 300, height: 300))
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        for (index, view) in views.enumerated() {
            view.frame = NSRect(x: 10, y: 10 + CGFloat(index) * 30, width: 120, height: 24)
            content.addSubview(view)
        }
        window.contentView = content
        return window
    }

    private func button(_ name: String, _ target: Target) -> NSButton {
        let button = NSButton(title: name, target: target, action: #selector(Target.act))
        button.setAccessibilityIdentifier(name)
        return button
    }

    private func verbs(_ node: Node) -> Set<RemoteLayerMessage.AccessibilityVerb> {
        Set([.press, .focus, .increment, .decrement, .setValue, .showMenu].filter { node.takes($0) })
    }

    @Test("each AppKit control lists what it takes, with its identifier, and a label nothing")
    func appKitActions() throws {
        let target = Target()
        let field = NSTextField(string: "old"), label = NSTextField(labelWithString: "label"), slider = NSSlider()
        field.setAccessibilityIdentifier("field")
        let popup = NSPopUpButton(frame: .zero, pullsDown: false), drawn = DrawnButton()
        popup.addItem(withTitle: "One")
        let window = window([button("go", target), field, label, slider, popup, drawn])
        defer { window.close() }
        let tree = RemoteLayerAccessibility(window: window).snapshot()
        let go = try #require(tree.first { $0.identifier == "go" })
        #expect(go.role == "AXButton" && verbs(go) == [.press, .focus])
        let text = try #require(tree.first { $0.identifier == "field" })
        #expect(text.role == "AXTextField" && verbs(text).isSuperset(of: [.focus, .setValue]) && verbs(text).isDisjoint(with: [.press, .increment, .decrement]))
        #expect(verbs(try #require(tree.first { $0.role == "AXStaticText" })) == [])
        #expect(verbs(try #require(tree.first { $0.role == "AXSlider" })) == [.increment, .decrement, .focus])
        #expect(verbs(try #require(tree.first { $0.role == "AXPopUpButton" })).isSuperset(of: [.press, .showMenu]))
        #expect(verbs(try #require(tree.first { $0.role == "AXButton" && $0.identifier == nil })) == [.press])
    }

    @Test("a set text reaches the field's delegate as typing does; a field that cannot be edited takes none")
    func setText() throws {
        let target = Target()
        let field = NSTextField(string: "old"), locked = NSTextField(string: "locked")
        field.delegate = target
        locked.isEditable = false
        locked.isSelectable = true
        let window = window([field, locked])
        defer { window.close() }
        let accessibility = RemoteLayerAccessibility(window: window)
        let nodes = accessibility.snapshot().filter { $0.role == "AXTextField" || $0.role == "AXStaticText" }
        for node in nodes { accessibility.perform(.init(seq: 1, id: node.id, verb: .setValue, value: "new")) }
        #expect(field.stringValue == "new" && target.typed == ["new"])
        #expect(locked.stringValue == "locked")
        #expect(accessibility.snapshot().first { $0.value == "new" }?.focused == false, "setting a value is not focusing the field")
    }

    @Test("a password field takes a value and shows none")
    func secureField() throws {
        let field = NSSecureTextField(string: "hunter2")
        let window = window([field])
        defer { window.close() }
        let accessibility = RemoteLayerAccessibility(window: window)
        let node = try #require(accessibility.snapshot().first { $0.isSecure })
        #expect(node.value.isEmpty)
        accessibility.perform(.init(seq: 1, id: node.id, verb: .setValue, value: "correct horse"))
        #expect(field.stringValue == "correct horse")
        #expect(accessibility.snapshot().allSatisfy { $0.value.isEmpty })
    }

    @Test("an id stays with its control as others come and go, and a control that left does nothing")
    func ids() async throws {
        let target = Target()
        let a = button("a", target), b = button("b", target)
        let window = window([a, b])
        defer { window.close() }
        let accessibility = RemoteLayerAccessibility(window: window)
        func id(_ name: String) -> Int? { accessibility.snapshot().first { $0.identifier == name }?.id }
        let first = try #require(id("a")), second = try #require(id("b"))
        a.removeFromSuperview()  // b now stands where a stood; no tree went to cmux since
        accessibility.perform(.init(seq: 1, id: first, verb: .press))
        try await Task.sleep(for: .milliseconds(100)) // test: proves nothing fires
        #expect(target.fired.isEmpty)
        #expect(id("b") == second)
        window.contentView?.addSubview(button("c", target), positioned: .below, relativeTo: b)
        #expect(id("b") == second)
        #expect(id("c") != first)
        accessibility.perform(.init(seq: 2, id: second, verb: .press))
        for _ in 0..<100 where target.fired.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(target.fired == ["b"])
        b.isEnabled = false
        accessibility.perform(.init(seq: 3, id: second, verb: .press))
        try await Task.sleep(for: .milliseconds(100)) // test: proves nothing fires
        #expect(target.fired == ["b"])
    }

    @Test("a press that came with the one that removed its control does nothing")
    func pressOfARemovedControl() async throws {
        let target = Target()
        let a = button("a", target), b = button("b", target), c = button("c", target)
        let window = window([a, b, c])
        defer { window.close() }
        target.then = { a.removeFromSuperview(); b.isEnabled = false }
        let accessibility = RemoteLayerAccessibility(window: window)
        let tree = accessibility.snapshot()
        for (index, name) in ["a", "a", "b", "c"].enumerated() {
            accessibility.perform(.init(seq: UInt64(index), id: try #require(tree.first { $0.identifier == name }).id, verb: .press))
        }
        for _ in 0..<100 where !target.fired.contains("c") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(target.fired == ["a", "c"])
    }

    @MainActor final class Rows300: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let target = Target()
        var made: Set<Int> = []
        func numberOfRows(in tableView: NSTableView) -> Int { 300 }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            made.insert(row)
            let button = NSButton(title: "Row \(row)", target: target, action: #selector(Target.act))
            button.setAccessibilityIdentifier("row \(row)")
            return button
        }
    }

    /// AppKit's rows and cells answer only its older attributes: the tree showed a table with nothing in it.
    @Test("a table shows its rows on show, with what is in them, and makes no others")
    func tableRows() throws {
        let rows = Rows300(), table = NSTableView(), scroll = NSScrollView()
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.dataSource = rows
        table.delegate = rows
        scroll.documentView = table
        let window = window([scroll])
        defer { window.close() }
        scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        window.layoutIfNeeded()
        let accessibility = RemoteLayerAccessibility(window: window)
        let tree = accessibility.snapshot(), made = rows.made
        let button = try #require(tree.first { $0.identifier == "row 0" })
        let cell = try #require(tree.first { $0.id == button.parent }), row = try #require(tree.first { $0.id == cell.parent })
        #expect(cell.role == "AXCell" && row.role == "AXRow" && row.width > 0 && row.height > 0)
        #expect(tree.count { $0.role == "AXRow" } < 30 && made.count < 30)
        #expect(accessibility.snapshot().map(\.id) == tree.map(\.id) && rows.made == made)
    }

    @MainActor @Observable final class Model {
        var rows = (0..<200).map { "Row \($0)" }
        var text = ""
        var deleted: [String] = []
    }

    struct Rows: View {
        @Bindable var model: Model
        var body: some View {
            VStack {
                Text("Title").accessibilityIdentifier("title")
                TextField("Name", text: $model.text).accessibilityIdentifier("name")
                List(model.rows, id: \.self) { row in
                    HStack {
                        Text(row)
                        Button("Delete") { model.deleted.append(row); model.rows.removeAll { $0 == row } }.accessibilityIdentifier("delete \(row)")
                    }
                }
            }
        }
    }

    @Test("SwiftUI's controls keep their ids, list what they take and hear a set text")
    func swiftUI() async throws {
        RemoteLayerApplication.adopt(.shared)
        guard let screen = NSScreen.screens.first else { return }
        RemoteLayerAccessibility.enableClientAccessibility(RemoteLayerApplication.shared)
        let window = RemoteLayerWindow(size: NSSize(width: 300, height: 400))
        window.setFrameOrigin(NSPoint(x: screen.frame.minX + 40, y: screen.frame.minY + 40))
        let model = Model()
        let host = NSHostingView(rootView: Rows(model: model))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        let accessibility = RemoteLayerAccessibility(window: window)
        func node(_ name: String) async throws -> Node {
            for _ in 0..<150 {
                if let node = accessibility.snapshot().first(where: { $0.identifier == name }) { return node }
                try await Task.sleep(for: .milliseconds(20))
            }
            let seen = accessibility.snapshot().prefix(40).map { "\($0.id) \($0.role) \($0.identifier ?? "-") '\($0.label)' \(verbs($0))" }
            return try #require(nil as Node?, "no \(name): \(seen.joined(separator: "\n"))")
        }
        let first = try await node("delete Row 0"), second = try await node("delete Row 1")
        #expect(first.role == "AXButton" && verbs(first).contains(.press) && verbs(first).isDisjoint(with: [.increment, .decrement]), "\(verbs(first))")
        #expect(verbs(try await node("title")).isDisjoint(with: [.press, .increment, .decrement, .setValue]))
        let field = try await node("name")
        #expect(field.takes(.setValue) && field.takes(.focus) && !field.takes(.press), "\(field.role) \(verbs(field))")
        let before = accessibility.snapshot(), after = accessibility.snapshot()
        #expect(before.map(\.id) == after.map(\.id), "an unchanged view gives the same ids")

        accessibility.perform(.init(seq: 1, id: field.id, verb: .setValue, value: "typed"))
        for _ in 0..<100 where model.text != "typed" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.text == "typed")

        accessibility.perform(.init(seq: 2, id: first.id, verb: .press))
        for _ in 0..<100 where model.deleted.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.deleted == ["Row 0"])
        for _ in 0..<100 where accessibility.snapshot().contains(where: { $0.identifier == "delete Row 0" }) { try await Task.sleep(for: .milliseconds(20)) }
        // The held element of the row that went deletes nothing; the next row's is still that row's.
        accessibility.perform(.init(seq: 3, id: first.id, verb: .press))
        try await Task.sleep(for: .milliseconds(200)) // test: proves nothing fires
        #expect(model.deleted == ["Row 0"])
        #expect(try await node("delete Row 1").id == second.id)

        // Every id names one row's button however the list reuses its views as it scrolls.
        var names: [Int: String] = [:]
        let scroll = try #require(Self.scrollView(in: host))
        for step in 0..<12 {
            for node in accessibility.snapshot() {
                guard let name = node.identifier, name.hasPrefix("delete") else { continue }
                #expect(names[node.id] == nil || names[node.id] == name, "id \(node.id) was \(names[node.id] ?? "") and is \(name)")
                names[node.id] = name
            }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 180))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(names.count > 20)
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }
}
