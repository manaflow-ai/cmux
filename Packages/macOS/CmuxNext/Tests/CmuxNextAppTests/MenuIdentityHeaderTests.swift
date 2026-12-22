import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSidebarActions
import CmuxNextTestSupport
import Testing

/// The workspace and group menus open as Chrome's tab-group menu does (Leo 2026-10-20): the name
/// in an editable field and the colors as swatches, in place of Rename… and the color submenu.
@MainActor @Suite(.closesItsWindows)
struct MenuIdentityHeaderTests {
    private let target = ActionTargetRef(kind: .workspace, id: "ws")

    /// A registry whose rename records the name it was given, and a workspace menu built from it.
    private func workspaceMenu() -> (ActionRegistry, NSMenu, Box) {
        let registry = ActionRegistry.standard()
        let renamed = Box()
        registry.bind("renameWorkspace", invoke: { renamed.names.append($0["name"]?.stringValue ?? "") })
        registry.bind("palette.workspaceColor", invoke: { _ in })
        registry.bind("moveWorkspaceToGroup", invoke: { _ in })
        return (registry, registry.makeContextMenu(for: .workspaceRow, target: target), renamed)
    }

    @Test func theNameFieldAndSwatchesReplaceRenameAndTheColorRow() throws {
        let (registry, menu, _) = workspaceMenu()
        let colors = try #require(menu.items.first { $0.submenu?.items.contains { ActionRegistry.menuRun(of: $0)?.id == "palette.workspaceColor" } == true })
        let colorCount = colors.submenu?.items.filter { MenuIdentityHeader.color(of: $0) != nil }.count ?? 0
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace")

        let header = try #require(menu.items.first?.view as? MenuIdentityHeaderView, "the menu opens with the header")
        #expect(menu.items[1].isSeparatorItem)
        #expect(header.field?.stringValue == "api")
        #expect(header.strip != nil && colorCount >= 2)
        let ids = menu.items.compactMap { ActionRegistry.menuRun(of: $0)?.id }
        #expect(!ids.contains("renameWorkspace"), "Rename… is the field now")
        #expect(!menu.items.contains { $0.submenu?.items.contains { ActionRegistry.menuRun(of: $0)?.id == "palette.workspaceColor" } == true })
    }

    @Test func aChangedNameRenamesOnceAndAnUnchangedOneDoesNot() throws {
        let (registry, menu, renamed) = workspaceMenu()
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace")
        let field = try #require((menu.items.first?.view as? MenuIdentityHeaderView)?.field)

        field.commit()
        #expect(renamed.names.isEmpty, "closing with the same name renames nothing")

        field.reset()
        field.stringValue = "  api server "
        field.commit()
        field.commit()
        #expect(renamed.names == ["api server"])

        field.reset()
        field.stringValue = "   "
        field.commit()
        #expect(renamed.names == ["api server"], "a blank name is not a rename")
    }

    /// Escape closes the menu before the field sees the key (live dogfood, 2026-10-20): the menu
    /// closing on an Escape press keeps the old name, as Escape on any menu cancels.
    @Test func closingTheMenuWithEscapeRenamesNothing() throws {
        let (registry, menu, renamed) = workspaceMenu()
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace")
        let field = try #require((menu.items.first?.view as? MenuIdentityHeaderView)?.field)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                   context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                   isARepeat: false, keyCode: 53))

        field.reset()
        field.stringValue = "ch"
        field.menuClosed(by: escape)
        #expect(renamed.names.isEmpty, "Escape keeps the old name")

        field.reset()
        field.stringValue = "de"
        field.menuClosed(by: nil)
        #expect(renamed.names == ["de"], "a click outside keeps what was typed")
    }

    /// The field takes the keyboard as the menu opens, with the caret after the name, not the whole name
    /// selected (Lucas 2026-11-27): a keystroke adds to the name.
    @Test func theFieldOpensFocusedWithTheCaretAfterTheName() throws {
        let (registry, menu, _) = workspaceMenu()
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace")
        let header = try #require(menu.items.first?.view as? MenuIdentityHeaderView)
        let field = try #require(header.field)
        let window = NSWindow(contentRect: header.frame, styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        window.contentView = header
        let editor = try #require(field.currentEditor(), "the field has the keyboard on open")
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange == NSRange(location: 3, length: 0), "the caret is after \"api\", nothing selected")
    }

    /// manaflow-ai/cmux#71459: ⌘A did nothing in the name field. The open menu hands the key to the field's editor,
    /// and the main menu's Select All can't run while a menu tracks; the field's ``MenuFieldEditor`` runs it.
    @Test func editShortcutsWorkInTheNameField() throws {
        let (registry, menu, _) = workspaceMenu()
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace")
        let header = try #require(menu.items.first?.view as? MenuIdentityHeaderView)
        let field = try #require(header.field)
        // Only the open menu's own window keeps a view's `enclosingMenuItem`: moving the header into a test window
        // takes it out of its item (measured on macOS 26.7 and 27.0). So the header stays the item's view, out of
        // any window, and the field editor sits in the field, as AppKit places it while the field edits.
        let editor = try #require(field.cell?.fieldEditor(for: field) as? MenuFieldEditor, "the name field edits with the menu's field editor")
        let undo = WindowUndo()
        editor.delegate = undo
        editor.allowsUndo = true
        editor.string = field.stringValue
        field.addSubview(editor)
        // The delegate is not retained: keep it to the end, then take it off.
        defer { withExtendedLifetime((undo, menu)) { editor.delegate = nil }; editor.removeFromSuperview() }
        #expect(editor.enclosingMenuItem === menu.items.first)
        func command(_ character: String, _ keyCode: UInt16, shift: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : .command, timestamp: 0,
                                          windowNumber: 0, context: nil, characters: character,
                                          charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
        }

        editor.keyDown(with: try command("a", 0))
        #expect(editor.selectedRange == NSRange(location: 0, length: 3), "⌘A selects the whole name")

        editor.insertText("web", replacementRange: editor.selectedRange)
        editor.breakUndoCoalescing()
        #expect(editor.string == "web")
        editor.keyDown(with: try command("z", 6))
        #expect(editor.string == "api", "⌘Z puts the typed-over name back")
        editor.keyDown(with: try command("Z", 6, shift: true))
        #expect(editor.string == "web", "⇧⌘Z types it again")
    }

    /// A multi-row selection renames no one row: the header is the swatches alone.
    @Test func aSelectionGetsSwatchesWithoutAField() throws {
        let (registry, menu, _) = workspaceMenu()
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: nil, rename: "renameWorkspace")
        let header = try #require(menu.items.first?.view as? MenuIdentityHeaderView)
        #expect(header.field == nil && header.strip != nil)
    }

    /// A rename that can't run on the target keeps its (disabled) row and gets no dead field.
    @Test func aRenameThatCannotRunKeepsItsRowAndShowsNoField() throws {
        let registry = ActionRegistry.standard()
        registry.bind("renameWorkspace", isEnabled: { false }, invoke: { _ in })
        registry.bind("palette.workspaceColor", invoke: { _ in })
        let menu = registry.makeContextMenu(for: .workspaceRow, target: target)
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace")
        let header = try #require(menu.items.first?.view as? MenuIdentityHeaderView)
        #expect(header.field == nil)
        #expect(menu.items.contains { ActionRegistry.menuRun(of: $0)?.id == "renameWorkspace" })
    }

    /// A workspace menu whose Edit and Clear Workspace Description record what they were given, with its header
    /// built for a workspace described `description` (classic's row menu edited the description).
    private func describedMenu(_ description: String?) throws -> (NSMenu, MenuIdentityHeaderView, Box) {
        let (registry, menu, _) = workspaceMenu()
        let described = Box()
        registry.bind("editWorkspaceDescription", invoke: { described.names.append("edit:" + ($0["description"]?.stringValue ?? "<none>")) })
        registry.bind("palette.clearWorkspaceDescription", invoke: { _ in described.names.append("clear") })
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace",
                                   description: description, describe: "editWorkspaceDescription",
                                   clearDescription: "palette.clearWorkspaceDescription")
        return (menu, try #require(menu.items.first?.view as? MenuIdentityHeaderView), described)
    }

    /// The description rows leave the menu for a Description field under the name, holding the description:
    /// the menu gains no row for them (the Menu Redesign's cap).
    @Test func theDescriptionFieldReplacesTheDescriptionRows() throws {
        let (menu, header, _) = try describedMenu("ship the beta")
        let field = try #require(header.descriptionField)
        #expect(field.stringValue == "ship the beta")
        #expect(field.placeholderString == "Description")
        #expect(header.fields.first === header.field && header.fields.last === field)
        #expect(header.box(at: 1).maxY < header.box(at: 0).minY, "the description's box sits under the name's")
        let ids = menu.items.compactMap { ActionRegistry.menuRun(of: $0)?.id }
        #expect(!ids.contains("editWorkspaceDescription") && !ids.contains("palette.clearWorkspaceDescription"))
    }

    /// A changed description saves once through Edit Workspace Description with its text (no prompt), an
    /// unchanged one saves nothing, and an emptied one runs Clear Workspace Description.
    @Test func theDescriptionFieldSavesAndClears() throws {
        let (_, header, described) = try describedMenu("ship the beta")
        let field = try #require(header.descriptionField)
        field.commit()
        #expect(described.names.isEmpty, "closing with the same description saves nothing")

        field.reset()
        field.stringValue = "  ship the release  "
        field.commit()
        field.commit()
        #expect(described.names == ["edit:ship the release"])

        field.reset()
        field.stringValue = "  "
        field.commit()
        #expect(described.names == ["edit:ship the release", "clear"])
    }

    /// A workspace with no description gets an empty field; typing one saves it, closing it empty saves nothing.
    @Test func anUndescribedWorkspaceGetsAnEmptyField() throws {
        let (_, header, described) = try describedMenu(nil)
        let field = try #require(header.descriptionField)
        #expect(field.stringValue.isEmpty)
        field.commit()
        #expect(described.names.isEmpty)
        field.reset()
        field.stringValue = "notes"
        field.menuClosed(by: nil)
        #expect(described.names == ["edit:notes"], "a click outside keeps what was typed")
    }

    /// A description edit that can't run (a daemon without `workspace-description-v1`) keeps its rows and gets
    /// no dead field; a selection's menu gets none.
    @Test func aDescriptionThatCannotRunKeepsItsRows() throws {
        let registry = ActionRegistry.standard()
        registry.bind("renameWorkspace", invoke: { _ in })
        registry.bind("palette.workspaceColor", invoke: { _ in })
        registry.bind("editWorkspaceDescription", isEnabled: { false }, invoke: { _ in })
        let menu = registry.makeContextMenu(for: .workspaceRow, target: target)
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace",
                                   description: "x", describe: "editWorkspaceDescription", clearDescription: "palette.clearWorkspaceDescription")
        let header = try #require(menu.items.first?.view as? MenuIdentityHeaderView)
        #expect(header.field != nil && header.descriptionField == nil)
        #expect(menu.items.contains { ActionRegistry.menuRun(of: $0)?.id == "editWorkspaceDescription" })

        let (_, selection, _) = workspaceMenu()
        MenuIdentityHeader.install(in: selection, registry: registry, target: target, name: nil, rename: "renameWorkspace",
                                   description: "x", describe: "editWorkspaceDescription")
        #expect((selection.items.first?.view as? MenuIdentityHeaderView)?.descriptionField == nil)
    }

    /// #39953: the strip keeps a swatch's press. A press it handed up the responder chain went to the open menu's
    /// tracking, which then kept the release, so the swatch's color never ran. This guards that mechanism (the press
    /// never reaches the menu); it calls the strip's handlers directly, so it is not a real menu click.
    @Test func aClickOnASwatchKeepsThePressAndRunsItsColor() throws {
        let registry = ActionRegistry.standard()
        let colored = Box()
        registry.bind("renameWorkspace", invoke: { _ in })
        registry.bind("palette.workspaceColor", invoke: { colored.names.append($0["color"]?.stringValue ?? "") })
        let menu = registry.makeContextMenu(for: .workspaceRow, target: target)
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "api", rename: "renameWorkspace")
        let header = try #require(menu.items.first?.view as? MenuIdentityHeaderView)
        let strip = try #require(header.strip)
        let window = NSWindow(contentRect: header.frame, styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        window.contentView = header
        let menuTracking = PressRecorder()
        strip.nextResponder = menuTracking

        // The first color swatch (No Color is the one before it), at its center. 10 is MenuSwatchStrip.gap, which is
        // internal to CmuxNextDesign; a swatch's hit area reaches half a gap past it, so a small change still lands.
        let size = MenuMetrics.iconSize, x = MenuSwatchStrip.ringRoom + (size + 10) + size / 2
        let point = strip.convert(NSPoint(x: x, y: strip.bounds.midY), to: nil)
        for (type, send) in [(NSEvent.EventType.leftMouseDown, strip.mouseDown), (.leftMouseUp, strip.mouseUp)] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            send(event)
        }
        #expect(menuTracking.presses == 0, "the press went past the strip to the menu, which keeps the release")
        #expect(colored.names.count == 1 && colored.names.first?.isEmpty == false, "the swatch ran its color")
    }

    /// The group menu's colors are per-color actions (`workspaceGroup.color.<color>`).
    @Test func theGroupMenuReadsItsPerColorRows() {
        let registry = ActionRegistry.standard()
        let menu = registry.makeContextMenu(for: .workspaceGroup, target: ActionTargetRef(kind: .workspaceGroup, id: "g"),
                                            entries: [.submenu("workspaceGroup.setColor", [.action("workspaceGroup.color.blue"), .action("workspaceGroup.color.red")])])
        let colors = menu.items.first?.submenu?.items.compactMap(MenuIdentityHeader.color(of:)) ?? []
        #expect(colors == [.blue, .red])
    }
}

/// Stands in for the open menu's tracking: it records each press the strip hands up the responder chain.
@MainActor private final class PressRecorder: NSResponder {
    var presses = 0
    override func mouseDown(with event: NSEvent) { presses += 1 }
}

/// Stands in for the menu window's undo manager, which a field editor out of a window has not.
@MainActor private final class WindowUndo: NSObject, NSTextViewDelegate {
    let manager = UndoManager()
    func undoManager(for view: NSTextView) -> UndoManager? { manager }
}

@MainActor private final class Box {
    var names: [String] = []
}
