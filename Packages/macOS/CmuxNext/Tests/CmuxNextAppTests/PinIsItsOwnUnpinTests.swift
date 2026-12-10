import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Leo 2026-11-29: "i can neither unpin by clicking the pin icon nor can i do anything with right clicking the workspace.
/// you cant unpin right now. let's just add in the animation/toggle preview and the option to unpin pinned things to the
/// existing logci". A pinned row's pin is its own Unpin (`SidebarPinToggle`): it takes the click over the drawn pin,
/// previews the unpinned state under the pointer, and unpins in that direction, even where the pin predicate disagrees
/// with the drawn row (his NIGHTLY: the row sat in Pinned while the predicate read it unpinned).
@MainActor @Suite(.serialized, .closesItsWindows) struct PinIsItsOwnUnpinTests {
    /// The pinned tiles' harness with a pin predicate that reads nothing as pinned (the case on Leo's NIGHTLY), every
    /// named-direction pin recorded in `set`.
    final class Disagreeing {
        let pins = SidebarHoverPinTests.Pins(pinned: [])
        private(set) var set: [(WorkspaceID, Bool)] = []
        var harness: SidebarHomePinnedDragHarness { pins.harness }

        init() {
            pins.harness.list.model.workspaceSetPinned = { [unowned self] id, pinned in set.append((id, pinned)) }
            pins.harness.settle()
        }
    }

    static func middle(of view: NSView) -> NSPoint { view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil) }

    /// The pin takes the click: a hit on the drawn pin's middle reaches its toggle, which sits over the pin at a row
    /// control's size, and a click there unpins that row (pinned: false), never the toggle that would pin it again.
    @Test func aClickOnAPinnedTilesPinUnpinsIt() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let fixture = Disagreeing()
        defer { fixture.harness.close() }
        for pin in SidebarHomePinnedDragHarness.pins {
            let row = try fixture.harness.item(pin.id)
            let square = try #require(row.pinSquareFrame, "\(row.titleText): no pin drawn")
            let toggle = try #require(row.pinToggle, "\(row.titleText): its pin is only a mark")
            #expect(!toggle.button.isHidden, "\(row.titleText): the pin's toggle is hidden")
            let center = NSPoint(x: square.midX, y: square.midY)
            #expect(toggle.button.frame.contains(center), "\(row.titleText): the toggle \(toggle.button.frame) misses the pin \(square)")
            #expect(toggle.button.frame.width >= SidebarStyle.controlSize - 0.5, "\(row.titleText): the toggle is smaller than a row control")
            let hit = row.hitTest(row.convert(center, to: row.superview))
            #expect(hit === toggle.button, "\(row.titleText): a click on the pin reaches \(String(describing: hit)), not its toggle")
            toggle.button.performClick(nil)
            let workspace = PinnedLikeRegularTests.workspace(of: pin)
            #expect(fixture.set.last?.0 == workspace && fixture.set.last?.1 == false,
                    "\(row.titleText): the pin's click ran \(fixture.set), not Unpin of \(workspace.rawValue)")
        }
        #expect(fixture.pins.toggled.isEmpty, "a pin ran the toggle (\(fixture.pins.toggled)), which pins a row the predicate reads unpinned")
    }

    /// Under the pointer the pin previews Unpin: the drawn pin gives way and the toggle draws the struck-through glyph on
    /// its hover fill; leaving restores the pin. At rest the toggle draws nothing, so the pin looks as before.
    @Test func hoveringThePinPreviewsTheUnpinnedState() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let fixture = Disagreeing()
        defer { fixture.harness.close() }
        let pin = try #require(SidebarHomePinnedDragHarness.pins.first)
        let row = try fixture.harness.item(pin.id)
        let toggle = try #require(row.pinToggle)
        let rest = row.pinSquareView.alphaValue
        #expect(!toggle.isPreviewing, "the preview shows with no pointer")
        #expect(rest > 0.01, "the pin is clear at rest")
        #expect(toggle.button.image?.representations.isEmpty != false, "the toggle draws a glyph at rest, over the pin")
        PointerHover.setDebugPointer(Self.middle(of: toggle.button), in: fixture.harness.window)
        defer { PointerHover.setDebugPointer(nil, in: fixture.harness.window) }
        toggle.button.layoutSubtreeIfNeeded()
        #expect(toggle.isPreviewing, "the pointer on the pin shows no preview")
        #expect(row.pinSquareView.alphaValue < 0.01, "the pin still draws under the Unpin preview")
        #expect(toggle.button.image?.representations.isEmpty == false, "the preview draws no Unpin glyph")
        PointerHover.setDebugPointer(nil, in: fixture.harness.window)
        toggle.button.layoutSubtreeIfNeeded()
        #expect(!toggle.isPreviewing, "the preview stays after the pointer left")
        #expect(abs(row.pinSquareView.alphaValue - rest) < 0.01, "the pin did not come back after the preview")
    }

    /// A row drawn pinned offers its Unpin on hover even when the predicate reads it unpinned, and that Unpin unpins
    /// too. Its Unpin is its leading pin (one pin per row, Lucas 2026-12-01, `SidebarTileOnePinTests`), never a second
    /// one beside its ⋮; the test asked for that second one from before the one-pin rule and was red since.
    @Test func aPinnedTileOffersItsHoverUnpinWhateverThePredicateSays() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let fixture = Disagreeing()
        defer { fixture.harness.close() }
        let pin = try #require(SidebarHomePinnedDragHarness.pins.first)
        let row = try fixture.harness.item(pin.id)
        PinnedLikeRegularTests.hover(row, in: fixture.harness)
        defer { PointerHover.setDebugPointer(nil, in: fixture.harness.window) }
        #expect(SidebarHoverPinTests.buttons(labelled: CmuxNextSidebar.Strings.unpinWorkspace, in: row).isEmpty,
                "a second Unpin shows beside the ⋮ of a tile whose pin is its Unpin")
        let unpin = try #require(row.pinToggle, "a hovered tile in Pinned offers no Unpin when the predicate reads it unpinned")
        #expect(SidebarHoverPinTests.shows(unpin.button), "the hovered tile's pin offers no Unpin")
        _ = unpin.button.accessibilityPerformPress()
        #expect(fixture.set.last?.0 == PinnedLikeRegularTests.workspace(of: pin) && fixture.set.last?.1 == false,
                "its hover Unpin ran \(fixture.set)")
    }

    /// In edit mode a press on the pin drags the tile, as anywhere on it: the toggle steps aside.
    @Test func inEditModeThePinIsOnlyAMark() throws {
        let fixture = Disagreeing()
        defer { fixture.harness.close() }
        let pin = try #require(SidebarHomePinnedDragHarness.pins.first)
        let row = try fixture.harness.item(pin.id)
        row.isEditing = true
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        #expect(row.pinToggle?.button.isHidden != false, "the pin's toggle shows in edit mode")
    }

    /// A pinned group's bar pin is its own Unpin too: it takes the click over the pin and runs Unpin Group, not the fold.
    @Test func aClickOnAPinnedGroupsPinUnpinsIt() throws {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let groupID = GroupID("g-own-unpin")
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [
            .group(SidebarGroup(id: groupID, name: "Pinned group", color: .blue, isPinned: true,
                                workspaces: [SidebarWorkspace(id: WorkspaceID("w-own-unpin"), title: "a")])),
        ])])
        let list = SidebarListView(model: model)
        var ran: [(GroupID, String)] = []
        list.onGroupEditorItem = { ran.append(($0, $1)) }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.rowViews.values.forEach { $0.needsLayout = true; $0.layoutSubtreeIfNeeded() }
        let header = try #require(list.rowViews[.group(groupID)] as? GroupHeaderRowView, "no pinned group header")
        let square = try #require(header.pinSquareFrame, "the pinned group draws no pin")
        let toggle = try #require(header.pinToggle, "the group's pin is only a mark")
        let hit = header.hitTest(header.convert(NSPoint(x: square.midX, y: square.midY), to: header.superview))
        #expect(hit === toggle.button, "a click on the group's pin reaches \(String(describing: hit)), not its toggle (it folds the group)")
        toggle.button.performClick(nil)
        #expect(ran.last?.0 == groupID && ran.last?.1 == "workspaceGroup.togglePin", "the group's pin ran \(ran)")
    }
}
