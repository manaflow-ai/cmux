#if DEBUG
import CmuxNextControl
import CmuxNextSettings
import Testing

/// The `expect` kinds of `debug.action_stages` for what is around the window's content (``ActionStageSurround``): the
/// sidebar, a workspace's row, a group, the window, the app's windows and the palette.
@Suite struct ActionStageSurroundTests {
    private func read(_ change: (inout ActionStageSurround) -> Void = { _ in }) -> ActionStageSurround {
        var value = ActionStageSurround()
        value.rowPosition = 4
        value.rowArchived = false
        value.groupFolded = false
        value.windows = 1
        change(&value)
        return value
    }

    @Test func eachKindHoldsForItsOwnChangeAndNoOther() {
        let before = read()
        let changes: [(kind: String, after: ActionStageSurround)] = [
            ("sidebar", read { $0.sidebarHidden = true }),
            ("row", read { $0.rowPosition = 3 }),
            ("group_fold", read { $0.groupFolded = true }),
            ("full_screen", read { $0.fullScreen = true }),
            ("window_added", read { $0.windows = 2 }),
            ("window_removed", read { $0.windows = 0 }),
            ("palette", read { $0.paletteOpen = true }),
        ]
        for change in changes {
            for kind in ActionStageSurround.kinds.sorted() where kind != "palette_query" {
                #expect(change.after.changed(kind, since: before) == (kind == change.kind), "\(change.kind) read as \(kind)")
            }
        }
        #expect(ActionStageSurround.kinds.allSatisfy { !before.changed($0, since: before) })
    }

    @Test func aHiddenSidebarsRailOpeningIsASidebarChange() {
        let hidden = read { $0.sidebarHidden = true }
        let railOpen = read {
            $0.sidebarHidden = true
            $0.railOpen = true
        }
        #expect(railOpen.changed("sidebar", since: hidden))
        #expect(!hidden.changed("sidebar", since: hidden))
    }

    @Test func aRowThatLeftTheListCameBackOrChangedItsArchivedMarkIsARowChange() {
        let before = read()
        #expect(read { $0.rowPosition = nil }.changed("row", since: before))
        #expect(before.changed("row", since: read { $0.rowPosition = nil }))
        #expect(read { $0.rowArchived = true }.changed("row", since: before))
    }

    @Test func aGroupTheSidebarDoesNotShowIsNoFold() {
        #expect(!read { $0.groupFolded = nil }.changed("group_fold", since: read()))
        #expect(read().changed("group_fold", since: read { $0.groupFolded = true }))
    }

    @Test func thePalettesTextCountsOnlyWhileItIsOpen() {
        let open = read { $0.paletteOpen = true }
        let typed = read {
            $0.paletteOpen = true
            $0.paletteQuery = "b"
        }
        #expect(typed.changed("palette_query", since: open))
        #expect(!open.changed("palette_query", since: open))
        #expect(!read { $0.paletteQuery = "b" }.changed("palette_query", since: open))
    }

    @Test func theContentModesReadTheTransitionAndThePalettesRanking() {
        #expect(ActionStageSurround.settles("transition"))
        #expect(ActionStageSurround.settles("palette"))
        #expect(!ActionStageSurround.settles("prompt"))
        #expect(!ActionStageSurround.settles(nil))
        #expect(read().settled("transition"))
        #expect(!read { $0.inTransition = true }.settled("transition"))
        #expect(read { $0.inTransition = true }.settled("palette"))
        #expect(!read { $0.paletteRanking = true }.settled("palette"))
    }

    @Test func theReplyNamesEveryPolledFieldAndAReadAddsItsOwn() {
        let value = read {
            $0.rowArchived = nil
            $0.paletteQuery = "be"
            $0.groupRows = 200
            $0.spaces = [ActionStageSurround.Window(id: "w1", space: "default"), ActionStageSurround.Window(id: "w2", space: "room")]
        }
        let after = value.json
        #expect(after["row_position"] == JSONValue.number(4))
        #expect(after["row_archived"] == JSONValue.null)
        #expect(after["group_folded"] == JSONValue.bool(false))
        #expect(after["window_count"] == JSONValue.number(1))
        #expect(after["palette_query"] == JSONValue.string("be"))
        #expect(Set(after.keys) == ["sidebar_hidden", "rail_open", "row_position", "row_archived", "group_folded", "full_screen", "in_transition",
                                    "window_count", "palette_open", "palette_query"])
        let reply = value.read(workspace: "ws", panes: 2, tab: "a", tabs: ["a", "b"], contentKind: nil)
        #expect(reply["read"] == JSONValue.bool(true))
        #expect(reply["panes"] == JSONValue.number(2))
        #expect(reply["tabs"] == JSONValue.array([JSONValue.string("a"), JSONValue.string("b")]))
        #expect(reply["content_kind"] == JSONValue.null)
        #expect(reply["group_rows"] == JSONValue.number(200))
        #expect(reply["row_group"] == JSONValue.null)
        #expect(reply["windows"] == JSONValue.array([JSONValue.object(["id": JSONValue.string("w1"), "space": JSONValue.string("default")]),
                                                     JSONValue.object(["id": JSONValue.string("w2"), "space": JSONValue.string("room")])]))
        #expect(reply["row_position"] == JSONValue.number(4))
    }
}
#endif
