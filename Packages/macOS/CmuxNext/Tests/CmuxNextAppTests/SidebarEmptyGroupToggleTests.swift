import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// user, 2026-12-08: "expanding and collapsing an empty group doesn't work unless I use the context menu to do it."
/// A click on an empty pinned group's arrow or bar, and Space on its focused header, sent the open-group intent.
/// Nothing restores workspaces for that intent and the sidebar applies no change for it, so the arrow never turned;
/// the context menu's Expand and Collapse send the fold. Every group folds and opens on its header, whatever it holds.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarEmptyGroupToggleTests {
    /// The groups a header's click was written for.
    nonisolated enum Kind: String, CaseIterable, Sendable {
        case emptyPinned, emptyUnpinned, fullPinned

        var id: GroupID { GroupID("grp-" + rawValue) }
    }

    /// The ways a person folds a group on its header.
    nonisolated enum Way: String, CaseIterable, Sendable {
        case arrow, bar, space
    }

    /// A sidebar in a window with the three groups, and every intent the list sends. The intents are applied to the
    /// model as the app's bridge shows them, so a fold that was sent is a fold the model holds.
    final class Harness {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 280, height: 500), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let sidebar: SidebarView
        private(set) var intents: [SidebarIntent] = []

        init() {
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            let member = SidebarWorkspace(id: WorkspaceID("member"), title: "member")
            let nodes: [CmuxNextSidebar.SidebarNode] = [
                .group(SidebarGroup(id: Kind.emptyPinned.id, name: "Empty pinned", isCollapsed: true, isPinned: true, workspaces: [])),
                .group(SidebarGroup(id: Kind.emptyUnpinned.id, name: "Empty", isCollapsed: true, workspaces: [])),
                .group(SidebarGroup(id: Kind.fullPinned.id, name: "Full pinned", isCollapsed: true, isPinned: true, workspaces: [member])),
                .workspace(SidebarWorkspace(id: WorkspaceID("loose"), title: "loose")),
            ]
            sidebar = SidebarView(model: SidebarModel(sections: [CmuxNextSidebar.SidebarSection(kind: .machine(machine), nodes: nodes)]),
                                  design: DesignSettings())
            window.isReleasedWhenClosed = false
            sidebar.frame = NSRect(x: 0, y: 0, width: 280, height: 500)
            window.contentView?.addSubview(sidebar)
            settle()
            sidebar.list.model.onIntent = { [unowned self] intent in
                intents.append(intent)
                sidebar.list.model.apply(intent)
            }
        }

        var model: SidebarModel { sidebar.list.model }

        func close() {
            sidebar.list.groupEditor.hide()
            window.close()
        }

        /// The list drawn for the model as it is now.
        func settle() {
            sidebar.list.reload(animated: false)
            sidebar.layoutSubtreeIfNeeded()
        }

        /// Folds or opens `group` the way a person does it.
        func fold(_ group: GroupID, by way: Way) throws {
            let list = sidebar.list
            if way == .space {
                // Tab and the arrows put the ring on a header; Space acts on the ringed one.
                SidebarGroupKeys(list: list).setFocus(group)
                list.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                                 windowNumber: 0, context: nil, characters: " ",
                                                                 charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
            } else {
                let header = try #require(list.rowViews[.group(group)] as? GroupHeaderRowView)
                header.layoutSubtreeIfNeeded()
                let drawn = try #require(header.debugDisclosure).frame
                // A header that laid out no arrow still takes the click at its trailing edge.
                let arrow = drawn.width > 0 ? drawn : NSRect(x: header.bounds.maxX - 16, y: 0, width: 16, height: header.bounds.height)
                // The bar: between the name and the arrow, where a click folds at once (on the name it waits for a second click).
                let x = way == .arrow ? arrow.midX : (header.titleFrame.maxX + arrow.minX) / 2
                let location = header.convert(NSPoint(x: x, y: header.bounds.midY), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                               clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
                    if type == .leftMouseDown { list.mouseDown(with: event) } else { list.mouseUp(with: event) }
                }
            }
            settle()
        }
    }

    /// One line per case: `EMPTY-GROUP-TOGGLE kind=... way=... sent=... collapsed=before>after>back`.
    @Test(arguments: Kind.allCases, Way.allCases)
    func aHeaderFoldsAndOpensItsGroup(_ kind: Kind, _ way: Way) throws {
        let harness = Harness()
        defer { harness.close() }
        let id = kind.id
        let before = try #require(harness.model.group(id)?.isCollapsed)
        try harness.fold(id, by: way)
        let after = harness.model.group(id)?.isCollapsed
        let first = harness.intents
        try harness.fold(id, by: way)
        let back = harness.model.group(id)?.isCollapsed
        print("EMPTY-GROUP-TOGGLE kind=\(kind.rawValue) way=\(way.rawValue) sent=\(harness.intents.map { "\($0)" }) "
            + "collapsed=\(before)>\(String(describing: after))>\(String(describing: back))")
        #expect(first == [.toggleCollapse(.group(id))], "the first \(way.rawValue) on \(kind.rawValue) sent \(first)")
        #expect(after == !before, "the \(way.rawValue) did not turn \(kind.rawValue)")
        #expect(harness.intents == [.toggleCollapse(.group(id)), .toggleCollapse(.group(id))], "\(harness.intents)")
        #expect(back == before, "a second \(way.rawValue) did not turn \(kind.rawValue) back")
    }

    /// The open-group intent still changes nothing in the sidebar: no click or Space depends on it any more.
    @Test func theOpenGroupIntentChangesNothingHere() throws {
        let harness = Harness()
        defer { harness.close() }
        let id = Kind.emptyPinned.id
        harness.model.apply(.openGroup(id))
        #expect(harness.model.group(id)?.isCollapsed == true)
        #expect(harness.model.group(id)?.workspaces.isEmpty == true)
    }
}
