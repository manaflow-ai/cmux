import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A row drag that leaves the sidebar sideways is handed to the App's window drag (`onDragHandoff`): the list ends its
/// own drag and the App carries a ghost. Brought back over its own sidebar, the drag stayed the App's: a gap drawn by
/// the App's drop adapter, an outline around rows, a card that lags the pointer and a look unlike the list's, and a
/// release that the App wrote as its own move. Over its own sidebar the list takes the drag back
/// (`SidebarView.takesBackDrag`): its own card, under the pointer at the place in it the hand held, and its own drop.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarDragHandBackTests {
    static let ids = (1...5).map { WorkspaceID("w-\($0)") }

    static func sidebar() -> (SidebarView, NSWindow) {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes = ids.map { CmuxNextSidebar.SidebarNode.workspace(SidebarWorkspace(id: $0, title: $0.rawValue)) }
        let model = SidebarModel(sections: [CmuxNextSidebar.SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: ids[0])
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        window.contentView?.addSubview(sidebar)
        sidebar.list.groupEditor.ordersFront = false
        sidebar.list.reload(animated: false)
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, window)
    }

    static func event(_ type: NSEvent.EventType, _ point: NSPoint, in list: SidebarListView, _ window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: list.convert(point, to: nil), modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    static func screen(_ point: NSPoint, in list: SidebarListView, _ window: NSWindow) -> CGPoint {
        window.convertPoint(toScreen: list.convert(point, to: nil))
    }

    /// Lifts the first row, carries it a little and then out past the sidebar's right edge, where the App takes it.
    /// Returns the press's place in the card (the grab) and the handed-off offer.
    static func handOff(_ sidebar: SidebarView, _ window: NSWindow) throws -> (grab: CGPoint, offer: SidebarDragHandoff) {
        let list = sidebar.list
        var offered: SidebarDragHandoff?
        sidebar.onDragHandoff = { offered = $0; return true }
        let row = try #require(list.displayed.row(for: .workspace(ids[0])))
        let start = NSPoint(x: 80, y: row.y + row.height / 2)
        list.mouseDown(with: try event(.leftMouseDown, start, in: list, window))
        for dy: CGFloat in [4, 12] { list.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: start.x, y: start.y + dy), in: list, window)) }
        let drag = try #require(list.drag, "the row did not lift")
        let grab = CGPoint(x: drag.grabOffsetX, y: drag.grabOffsetY)
        list.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: 600, y: start.y + 40), in: list, window))
        let offer = try #require(offered, "the drag out of the sidebar was not handed off")
        #expect(list.drag == nil, "the list kept its drag after the App took it")
        return (grab, offer)
    }

    /// Back over its own sidebar the drag is the list's again: the same rows, its card under the pointer at the grab,
    /// a gap among the rows, and the list's own moves and release from then on.
    @Test func aDragCarriedOutAndBackOverItsSidebarIsTheListsOwnAgain() throws {
        let (sidebar, window) = Self.sidebar()
        defer { window.close() }
        window.orderFrontRegardless()
        let list = sidebar.list
        let (grab, offer) = try Self.handOff(sidebar, window)
        #expect(offer.workspaceIDs == [Self.ids[0]])
        let over = try #require(list.displayed.row(for: .workspace(Self.ids[3])))
        let back = NSPoint(x: 90, y: over.y + over.height / 2)
        #expect(sidebar.takesBackDrag(atScreenPoint: Self.screen(back, in: list, window)), "the list did not take its drag back")
        let drag = try #require(list.drag, "no list drag after the take-back")
        #expect(drag.payload == .workspaces([Self.ids[0]]), "the list took back \(drag.payload)")
        #expect(abs(drag.grabOffsetY - grab.y) < 0.5, "the card's grab moved: \(drag.grabOffsetY), not \(grab.y)")
        #expect(abs(drag.lift.frame.minY - (back.y - grab.y)) < 0.5,
                "the card's top is \(drag.lift.frame.minY), not under the pointer (\(back.y - grab.y))")
        #expect(drag.target != nil, "no gap among the rows after the take-back")
        // From here the list's own events move it, as a drag that never left.
        let next = NSPoint(x: back.x, y: back.y + 20)
        list.mouseDragged(with: try Self.event(.leftMouseDragged, next, in: list, window))
        #expect(list.drag === drag, "the list's next move did not carry the drag it took back")
        #expect(abs(drag.lift.frame.minY - (next.y - grab.y)) < 0.5, "the card did not follow the list's next move")
        list.cancelDrag()
    }

    /// Off the sidebar (past its edge, where the hand-off itself waits) nothing is taken back: the App keeps it.
    @Test func aDragStillBesideTheSidebarStaysTheApps() throws {
        let (sidebar, window) = Self.sidebar()
        defer { window.close() }
        window.orderFrontRegardless()
        let list = sidebar.list
        _ = try Self.handOff(sidebar, window)
        for x: CGFloat in [262, 600] {
            #expect(!sidebar.takesBackDrag(atScreenPoint: Self.screen(NSPoint(x: x, y: 100), in: list, window)), "taken back at x \(x)")
            #expect(list.drag == nil)
        }
    }

    /// A list that handed nothing off takes nothing: a plain press, or no press at all.
    @Test func aListThatHandedNothingOffTakesNothing() throws {
        let (sidebar, window) = Self.sidebar()
        defer { window.close() }
        window.orderFrontRegardless()
        let list = sidebar.list
        let point = NSPoint(x: 80, y: 40)
        #expect(!sidebar.takesBackDrag(atScreenPoint: Self.screen(point, in: list, window)), "taken back with no press")
        list.mouseDown(with: try Self.event(.leftMouseDown, point, in: list, window))
        #expect(!sidebar.takesBackDrag(atScreenPoint: Self.screen(point, in: list, window)), "a plain press was taken as a drag")
        #expect(list.drag == nil)
        list.mouseUp(with: try Self.event(.leftMouseUp, point, in: list, window))
    }
}
