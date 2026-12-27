import AppKit
@testable import CmuxRemoteLayerKit
import CmuxRemoteLayerWire
import SwiftUI
import Testing

/// The helper's window works its key view loop out again when it is next used (`autorecalculatesKeyViewLoop`), as an
/// app's own window does when its content is SwiftUI's hosting view.
///
/// Without it, AppKit laid each new table row out at once to work out its part of the Tab order. An assistive app that
/// reads a list's rows makes a row for every one off screen, so reading the helper's own elements took 1.6 times as long
/// as in the app's own window: cua-driver's look at the eval helper 831 ms, its 1 s limit cut 6 of 30 looks short and
/// it missed a button 5 times, against 131 ms for cmux's copy on the base (cmux21, 2026-12-23). And Tab never left
/// the first SwiftUI field. These make windows, which needs the window server: without one they skip.
@MainActor @Suite(.serialized)
struct RemoteLayerKeyViewLoopTests {
    /// A row view that counts the layouts AppKit asks of it.
    final class CountingRow: NSTableRowView {
        weak var rows: Rows?
        override func layoutSubtreeIfNeeded() {
            rows?.layouts += 1
            super.layoutSubtreeIfNeeded()
        }
    }

    /// The list's rows, and how many row views it made and AppKit laid out.
    final class Rows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var made = 0
        var layouts = 0
        func numberOfRows(in tableView: NSTableView) -> Int { 300 }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            made += 1
            let view = CountingRow()
            view.rows = self
            return view
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            // A cell laid out with constraints, as SwiftUI's and most apps' are: its row has a layout engine.
            let cell = NSTableCellView(), field = NSTextField(labelWithString: "row \(row)")
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                                         field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }
    }

    /// A list in a scroll view of 400 x 300 points: about 17 of its 300 rows show.
    static func list(_ rows: Rows) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("title")))
        table.dataSource = rows
        table.delegate = rows
        scroll.documentView = table
        return scroll
    }

    /// Reads the label and value of `count` cells of rows off screen, as an assistive app does through AppKit's
    /// attributes (a client's `AXDescription` makes the row's view). The rows made, the row layouts AppKit asked for
    /// meanwhile, and the milliseconds it took.
    static func readOffScreenCells(of scroll: NSScrollView, rows counts: Rows, count: Int) throws -> (made: Int, layouts: Int, ms: Double) {
        let table = try #require(scroll.documentView as? NSTableView)
        let get = NSSelectorFromString("accessibilityAttributeValue:")
        // By the attribute: the typed `accessibilityRows()` bridges AppKit's row stand-ins (`NSTableRow`) to a protocol
        // they do not declare, and traps.
        let rows = try #require(table.perform(get, with: "AXRows")?.takeUnretainedValue() as? [NSObject])
        let made = counts.made, layouts = counts.layouts, start = DispatchTime.now().uptimeNanoseconds
        var read = 0
        for row in rows.dropFirst(100).prefix(count) {
            for cell in (row.perform(get, with: "AXChildren")?.takeUnretainedValue() as? [NSObject]) ?? [] {
                _ = cell.perform(get, with: "AXDescription")
                _ = cell.perform(get, with: "AXValue")
                read += 1
            }
        }
        #expect(read == count, "one cell a row")
        return (counts.made - made, counts.layouts - layouts, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }

    @Test func readingRowsOffScreenLaysOutNoRow() throws {
        guard !NSScreen.screens.isEmpty else { return }
        RemoteLayerApplication.adopt(.shared)
        let rows = Rows(), scroll = Self.list(rows)
        let surface = RemoteLayerSurface(view: scroll)
        defer { surface.close() }
        surface.pause(false)
        surface.window.orderFrontRegardless()
        surface.canvas.layoutSubtreeIfNeeded()
        surface.window.displayIfNeeded()

        let pane = try Self.readOffScreenCells(of: scroll, rows: rows, count: 100)
        #expect(pane.made >= 100, "each row read off screen is made for the reader")
        // The budget: no row is laid out to be read. Before the fix, every row made was (100 of 100).
        #expect(pane.layouts == 0, "row layouts while reading \(pane.made) rows: \(pane.layouts), \(pane.ms) ms")

        // The same list in a window that works its order out at once lays out every row it makes: what the budget
        // above guards against, so a test that cannot see the cost fails here.
        let rowsBefore = Rows(), before = Self.list(rowsBefore)
        let window = NSWindow(contentRect: before.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.autorecalculatesKeyViewLoop = false
        window.contentView = before
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.close() }
        window.layoutIfNeeded()
        window.displayIfNeeded()
        let eager = try Self.readOffScreenCells(of: before, rows: rowsBefore, count: 100)
        #expect(eager.layouts >= 100, "the eager window laid out \(eager.layouts) of \(eager.made) rows, \(eager.ms) ms")
    }

    // MARK: Tab order

    struct SwiftUIFields: View {
        @State var first = "f1"
        @State var second = "f2"
        @State var third = "f3"
        var body: some View {
            VStack {
                TextField("first", text: $first)
                HStack {
                    TextField("second", text: $second)
                    TextField("third", text: $third)
                }
            }
            .padding()
            .frame(width: 300, height: 200)
        }
    }

    static func appKitFields() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        for (index, origin) in [NSPoint(x: 10, y: 150), NSPoint(x: 160, y: 150), NSPoint(x: 10, y: 100), NSPoint(x: 160, y: 100)].enumerated() {
            let field = NSTextField(string: "a\(index + 1)")
            field.frame = NSRect(origin: origin, size: NSSize(width: 120, height: 22))
            view.addSubview(field)
        }
        return view
    }

    static func swiftUIFields() -> NSView {
        let host = NSHostingView(rootView: SwiftUIFields())
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        return host
    }

    static func editableFields(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { subview in [subview as? NSTextField].compactMap(\.self).filter(\.isEditable) + editableFields(in: subview) }
    }

    /// The field being edited after each of four Tabs and two Shift-Tabs from the first field (by its text), each
    /// sent by `send` as the input method's command.
    static func tabOrder(in window: NSWindow, of view: NSView, send: (Selector) -> Void) throws -> [String] {
        let first = try #require(editableFields(in: view).min { $0.stringValue < $1.stringValue })
        #expect(window.makeFirstResponder(first))
        func editing() -> String {
            ((window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.stringValue ?? "\(window.firstResponder.map { type(of: $0) } as Any)"
        }
        var order = [editing()]
        for command in [#selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertTab(_:)),
                        #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)), #selector(NSResponder.insertBacktab(_:))] {
            send(command)
            order.append(editing())
        }
        return order
    }

    /// The order in a pane: cmux sends Tab and Shift-Tab as the input method's `insertTab:` and `insertBacktab:`.
    static func paneOrder(_ view: NSView) throws -> [String] {
        let surface = RemoteLayerSurface(view: view)
        defer { surface.close() }
        surface.pause(false)
        surface.window.orderFrontRegardless()
        surface.canvas.layoutSubtreeIfNeeded()
        var seq: UInt64 = 0
        return try tabOrder(in: surface.window, of: view) { command in
            seq += 1
            surface.input.text(.init(seq: seq, op: .command, command: NSStringFromSelector(command)))
        }
    }

    /// The order with the view as the content of a window of its own, as in an app.
    static func ownWindowOrder(_ view: NSView) throws -> [String] {
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        return try tabOrder(in: window, of: view) { command in (window.firstResponder as? NSTextView)?.doCommand(by: command) }
    }

    @Test func tabOrderOfAppKitFieldsIsTheOwnWindows() throws {
        guard !NSScreen.screens.isEmpty else { return }
        RemoteLayerApplication.adopt(.shared)
        let own = try Self.ownWindowOrder(Self.appKitFields())
        #expect(own == ["a1", "a2", "a3", "a4", "a1", "a4", "a3"])
        let pane = try Self.paneOrder(Self.appKitFields())
        #expect(pane == own, "in the pane \(pane), in its own window \(own)")
    }

    @Test func tabOrderOfSwiftUIFieldsIsTheOwnWindows() throws {
        guard !NSScreen.screens.isEmpty else { return }
        RemoteLayerApplication.adopt(.shared)
        let own = try Self.ownWindowOrder(Self.swiftUIFields())
        #expect(own == ["f1", "f2", "f3", "f1", "f2", "f1", "f3"])
        // Before the fix, Tab never left the first field in a pane: f1 seven times.
        let pane = try Self.paneOrder(Self.swiftUIFields())
        #expect(pane == own, "in the pane \(pane), in its own window \(own)")
    }
}
