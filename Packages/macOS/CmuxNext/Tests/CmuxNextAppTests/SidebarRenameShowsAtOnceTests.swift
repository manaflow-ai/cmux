import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A workspace renamed in the sidebar's editor shows its new name in the frame that closes the editor, with no motion:
/// the person typed it and saw it in the editor, so the title never rolls from the old name to it. A measured build
/// drew the old name for the first frames after Return and rolled it to the new one, the row's title rolling from the
/// name it drew before the editor covered it. A rename that is not the person's (an agent's) still rolls.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRenameShowsAtOnceTests {
    /// Runs `body` with motion on and the workspace title motion at its default (the roll).
    private static func withRollingTitles(_ body: () throws -> Void) rethrows {
        let store = TunableStore.shared
        store.activate(file: nil)
        store.register(SidebarTunables.all)
        let key = SidebarTunables.workspaceTitleMotion.key
        let previous = store.override(key)
        Motion.reduceMotionOverride = false
        defer {
            store.set(key, previous)
            Motion.reduceMotionOverride = nil
        }
        store.set(key, nil)
        try body()
    }

    /// The old words of a roll, drawn beside the new while it runs (`MotionGate.rollTitle`).
    private static func rolls(_ row: WorkspaceRowView) -> Bool {
        row.title.layer?.sublayers?.contains { $0.name == MotionGate.rollOutName } == true
            || row.title.layer?.animation(forKey: "workspace-title-motion") != nil
    }

    /// Opens the editor on the first workspace, types `name` and presses Return.
    private static func rename(_ harness: SidebarRenameInPlaceTests.Harness, to name: String) throws -> (WorkspaceID, WorkspaceRowView) {
        let list = harness.list
        let id = try #require(list.workspaces.keys.sorted { $0.rawValue < $1.rawValue }.first)
        let row = try #require(list.rowViews[.workspace(id)] as? WorkspaceRowView)
        row.layoutSubtreeIfNeeded()
        list.inlineRename.begin(.workspace(id))
        let field = try #require(harness.field, "the editor did not open on the workspace")
        #expect(row.title.stringValue != name, "the fixture's workspace is already named \(name)")
        field.stringValue = name
        list.inlineRename.end(commit: true, byKeyboard: true)
        return (id, row)
    }

    /// The model takes the name in the turn of Return, as the app's sidebar bridge applies it before it asks the daemon.
    @Test func theFrameThatClosesTheEditorShowsTheNewNameWithNoRoll() throws {
        try Self.withRollingTitles {
            let harness = try SidebarRenameInPlaceTests.Harness()
            defer { harness.close() }
            harness.list.model.onIntent = { [unowned list = harness.list] intent in list.model.apply(intent) }
            let (id, row) = try Self.rename(harness, to: "Renamed by hand")
            let shown = try #require(harness.list.rowViews[.workspace(id)] as? WorkspaceRowView)
            #expect(shown === row, "the rename replaced the row's view")
            shown.layoutSubtreeIfNeeded()
            #expect(!shown.title.isHidden, "the title is still hidden after the editor closed")
            #expect(shown.title.stringValue == "Renamed by hand", "the closing frame draws \(shown.title.stringValue)")
            #expect(!Self.rolls(shown), "the typed name rolls in from the old one")
        }
    }

    /// The model takes the name a turn later (a slow path): the closing frame still draws the typed name, and the
    /// model's arrival with that name moves nothing.
    @Test func aModelThatTakesTheNameLaterStillShowsItAtOnce() throws {
        try Self.withRollingTitles {
            let harness = try SidebarRenameInPlaceTests.Harness()
            defer { harness.close() }
            let (id, row) = try Self.rename(harness, to: "Renamed by hand")
            #expect(harness.intents.contains { if case .rename(id, "Renamed by hand") = $0 { true } else { false } },
                    "Return sent no rename")
            row.layoutSubtreeIfNeeded()
            #expect(!row.title.isHidden, "the title is still hidden after the editor closed")
            #expect(row.title.stringValue == "Renamed by hand", "the closing frame draws \(row.title.stringValue), not the typed name")
            #expect(!Self.rolls(row), "the closing frame rolls the title")

            harness.list.model.apply(.rename(id, "Renamed by hand"))
            harness.list.reload(animated: false)
            let shown = try #require(harness.list.rowViews[.workspace(id)] as? WorkspaceRowView)
            shown.layoutSubtreeIfNeeded()
            #expect(shown.title.stringValue == "Renamed by hand")
            #expect(!Self.rolls(shown), "the model's echo of the typed name rolls the title")
        }
    }

    /// A Return that changed nothing leaves the title as it was, at rest.
    @Test func anUnchangedNameStaysAtRest() throws {
        try Self.withRollingTitles {
            let harness = try SidebarRenameInPlaceTests.Harness()
            defer { harness.close() }
            let list = harness.list
            let id = try #require(list.workspaces.keys.sorted { $0.rawValue < $1.rawValue }.first)
            let row = try #require(list.rowViews[.workspace(id)] as? WorkspaceRowView)
            let before = row.title.stringValue
            list.inlineRename.begin(.workspace(id))
            list.inlineRename.end(commit: true, byKeyboard: true)
            row.layoutSubtreeIfNeeded()
            #expect(row.title.stringValue == before)
            #expect(!row.title.isHidden)
            #expect(!Self.rolls(row))
            #expect(harness.intents.allSatisfy { if case .rename = $0 { false } else { true } }, "an unchanged name was sent")
        }
    }
}
