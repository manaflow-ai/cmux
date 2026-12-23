import AppKit
import CmuxRemoteLayerKit
import CoreGraphics
import Foundation
import Testing
@testable import RemoteLayerSample

/// The sample's command line: what cmux appends for a sidebar helper, and the options cmux's own tests pass.
@Suite("The sample's arguments")
struct SampleArgumentsTests {
    @Test("no options: the pane sample")
    func plain() {
        let options = SampleArguments(["cmux-remote-layer-sample"])
        #expect(!options.sidebar)
        #expect(options.window == nil)
        #expect(!options.sidebarTestControls)
        #expect(options.startDelay == nil)
        #expect(!options.resizeMarkers)
        #expect(options.drawDelay == 0)
    }

    @Test("what cmux appends for the left sidebar")
    func sidebar() {
        let options = SampleArguments(["sample", "--start-delay", "2.5", "--cmux-sidebar", "--cmux-window", "window_7"])
        #expect(options.sidebar)
        #expect(options.window == "window_7")
        #expect(options.startDelay == 2.5)
        #expect(!options.sidebarTestControls)
    }

    @Test("test controls only on request")
    func controls() {
        #expect(SampleArguments(["sample", "--cmux-sidebar", "--sidebar-test-controls"]).sidebarTestControls)
    }

    @Test("a missing value, or another option in its place, is no value")
    func missingValues() {
        #expect(SampleArguments(["sample", "--cmux-sidebar", "--cmux-window"]).window == nil)
        #expect(SampleArguments(["sample", "--cmux-window", "--cmux-sidebar"]).window == nil)
        #expect(SampleArguments(["sample", "--cmux-window", "--cmux-sidebar"]).sidebar)
        #expect(SampleArguments(["sample", "--cmux-window", ""]).window == nil)
    }

    @Test("delays that are not numbers of zero or more are dropped")
    func delays() {
        #expect(SampleArguments(["sample", "--start-delay", "soon"]).startDelay == nil)
        #expect(SampleArguments(["sample", "--start-delay", "-1"]).startDelay == nil)
        #expect(SampleArguments(["sample", "--start-delay", "0"]).startDelay == nil)
        #expect(SampleArguments(["sample", "--start-delay", "inf"]).startDelay == nil)
        #expect(SampleArguments(["sample", "--draw-delay", "40", "--resize-markers"]).drawDelay == 40)
        #expect(SampleArguments(["sample", "--draw-delay", "40", "--resize-markers"]).resizeMarkers)
        #expect(SampleArguments(["sample", "--draw-delay", "nan"]).drawDelay == 0)
    }
}

/// The static rows the sidebar sample shows until helper access gives it cmux's, and the seam's behavior.
@Suite("The sidebar sample's static data")
@MainActor
struct StaticSidebarDataTests {
    @Test("Chief, then workspaces, with one selected and every status shown")
    func content() {
        let data = StaticSidebarData(window: "window_1")
        let snapshot = data.snapshot
        #expect(data.window == "window_1")
        #expect(snapshot.chief.title == "Chief")
        #expect(snapshot.entries.first == snapshot.chief)
        #expect(snapshot.entries.count == snapshot.workspaces.count + 1)
        #expect(Set(snapshot.entries.map(\.id)).count == snapshot.entries.count)
        #expect(Set(snapshot.workspaces.map(\.status)) == Set(SidebarStatus.allCases))
        #expect(snapshot.workspaces.contains { $0.unread > 99 })
        #expect(snapshot.selectedIndex == 1)
    }

    @Test("selecting a row selects it, reads it and says so once")
    func select() throws {
        let data = StaticSidebarData(window: nil)
        var changes = 0
        data.onChange = { changes += 1 }
        let target = try #require(data.snapshot.workspaces.first { $0.unread > 0 })
        data.select(target.id)
        #expect(data.snapshot.selected == target.id)
        #expect(data.snapshot.workspaces.first { $0.id == target.id }?.unread == 0)
        #expect(changes == 1)
        data.select(target.id)
        #expect(changes == 1)
    }

    @Test("Chief can be selected")
    func selectChief() {
        let data = StaticSidebarData(window: nil)
        data.select(data.snapshot.chief.id)
        #expect(data.snapshot.selectedIndex == 0)
        #expect(data.snapshot.chief.unread == 0)
    }

    @Test("an id no row has changes nothing")
    func selectUnknown() {
        let data = StaticSidebarData(window: nil)
        let before = data.snapshot
        var changes = 0
        data.onChange = { changes += 1 }
        data.select("workspace-none")
        #expect(data.snapshot == before)
        #expect(changes == 0)
    }
}

@Suite("The sidebar sample's snapshot")
struct SidebarSnapshotTests {
    static let snapshot = SidebarSnapshot(
        chief: SidebarEntry(id: "chief", title: "Chief", status: .idle, unread: 0),
        workspaces: [
            SidebarEntry(id: "a", title: "Alpha", status: .working, unread: 0),
            SidebarEntry(id: "b", title: "Beta", status: .needsYou, unread: 3),
        ],
        selected: "b"
    )

    @Test("the selected row's index counts Chief as row 0")
    func selectedIndex() {
        var snapshot = Self.snapshot
        #expect(snapshot.selectedIndex == 2)
        snapshot.selected = "chief"
        #expect(snapshot.selectedIndex == 0)
        snapshot.selected = "gone"
        #expect(snapshot.selectedIndex == nil)
        snapshot.selected = nil
        #expect(snapshot.selectedIndex == nil)
    }

    @Test("arrow keys stop at both ends, and start at an end with no row yet")
    func arrows() {
        let snapshot = Self.snapshot
        #expect(snapshot.index(from: 0, by: 1) == 1)
        #expect(snapshot.index(from: 2, by: 1) == 2)
        #expect(snapshot.index(from: 0, by: -1) == 0)
        #expect(snapshot.index(from: nil, by: 1) == 0)
        #expect(snapshot.index(from: nil, by: -1) == 2)
    }

    @Test("accessibility reads the title, a status worth telling and the unread count")
    func labels() {
        #expect(Self.snapshot.chief.accessibilityLabel == "Chief")
        #expect(Self.snapshot.workspaces[0].accessibilityLabel == "Alpha, working")
        #expect(Self.snapshot.workspaces[1].accessibilityLabel == "Beta, needs you, 3 unread")
    }
}

/// Rows and their parts for every width cmux gives a sidebar (160 to 360 points), and narrower.
@Suite("The sidebar sample's layout")
struct SidebarLayoutTests {
    @Test("rows stack under Chief and the content is as tall as its rows")
    func rows() {
        let layout = SidebarLayout(width: 240, workspaceCount: 3)
        let chief = layout.rowFrame(0)
        #expect(chief == CGRect(x: 8, y: 6, width: 224, height: 34))
        #expect(layout.rowFrame(1).minY == chief.maxY + SidebarLayout.gap)
        #expect(layout.rowFrame(2).minY == layout.rowFrame(1).maxY)
        #expect(layout.contentHeight == layout.rowFrame(3).maxY + SidebarLayout.bottom)
        #expect(SidebarLayout(width: 240, workspaceCount: 0).contentHeight == 46)
    }

    @Test("a point finds its row, and nothing between or past the rows")
    func hit() {
        let layout = SidebarLayout(width: 240, workspaceCount: 3)
        #expect(layout.index(atY: 0) == nil)
        #expect(layout.index(atY: 6) == 0)
        #expect(layout.index(atY: 39.5) == 0)
        #expect(layout.index(atY: 42) == nil)
        #expect(layout.index(atY: 46) == 1)
        #expect(layout.index(atY: 46 + 30) == 2)
        #expect(layout.index(atY: 46 + 89.5) == 3)
        #expect(layout.index(atY: 46 + 90) == nil)
        for index in 0...3 {
            #expect(layout.index(atY: layout.rowFrame(index).midY) == index)
        }
    }

    @Test("the badge: none at zero, the count, 99+ past 99")
    func badge() {
        let layout = SidebarLayout(width: 200, workspaceCount: 1)
        #expect(layout.badgeText(0) == nil)
        #expect(layout.badgeText(-4) == nil)
        #expect(layout.badgeText(7) == "7")
        #expect(layout.badgeText(99) == "99")
        #expect(layout.badgeText(100) == "99+")
        #expect(layout.badgeWidth(0) == 0)
        #expect(layout.badgeWidth(7) == 18)
        #expect(layout.badgeWidth(42) == 24)
        #expect(layout.badgeWidth(1_000) == 30)
    }

    @Test("at every width the parts stay in the row, in order, and the title takes the rest", arguments: [160, 200, 259, 260, 300, 360] as [CGFloat])
    func parts(width: CGFloat) throws {
        let layout = SidebarLayout(width: width, workspaceCount: 4)
        let row = layout.rowFrame(1).size
        #expect(row.width == width - 16)
        for unread in [0, 5, 250] {
            for word in [false, true] {
                let parts = layout.parts(rowSize: row, unread: unread, statusWord: word)
                #expect(parts.mark.minX == SidebarLayout.padding)
                #expect(parts.title.minX == parts.mark.maxX + SidebarLayout.markGap)
                #expect(parts.title.width >= 60)
                var edge = parts.title.maxX
                #expect((parts.statusWord != nil) == (word && width >= 260))
                if let status = parts.statusWord {
                    #expect(status.minX == edge + SidebarLayout.partGap)
                    edge = status.maxX
                }
                #expect((parts.badge != nil) == (unread > 0))
                if let badge = parts.badge {
                    #expect(badge.minX == edge + SidebarLayout.partGap)
                    edge = badge.maxX
                }
                #expect(edge == row.width - SidebarLayout.padding)
                for part in [parts.mark, parts.title, parts.statusWord, parts.badge].compactMap({ $0 }) {
                    #expect(part.minY >= 0 && part.maxY <= row.height)
                }
            }
        }
    }

    @Test("a longer badge and a status word only shorten the title")
    func titleGivesWay() {
        let layout = SidebarLayout(width: 300, workspaceCount: 1)
        let row = layout.rowFrame(1).size
        let plain = layout.parts(rowSize: row, unread: 0, statusWord: false).title
        let badged = layout.parts(rowSize: row, unread: 12, statusWord: false).title
        let both = layout.parts(rowSize: row, unread: 12, statusWord: true).title
        #expect(plain.minX == badged.minX && badged.minX == both.minX)
        #expect(plain.width - badged.width == 24 + SidebarLayout.partGap)
        #expect(badged.width - both.width == SidebarLayout.statusWordWidth + SidebarLayout.partGap)
    }

    @Test("narrower than cmux ever gives: nothing goes negative")
    func tooNarrow() {
        for width in [0, 10, 40, 80] as [CGFloat] {
            let layout = SidebarLayout(width: width, workspaceCount: 2)
            let row = layout.rowFrame(1)
            #expect(row.width >= 0)
            #expect(layout.parts(rowSize: row.size, unread: 250, statusWord: true).title.width >= 0)
        }
    }
}

/// The sidebar sample's rows from `snapshot.get`, read through `helper.cmux`.
@Suite("The sidebar sample's rows from cmux")
struct SidebarLiveSnapshotTests {
    static let chief = SidebarEntry(id: "chief", title: "Chief", status: .idle, unread: 0)
    static let text = """
    {"topology": {
      "windows": [{"id": "win_1", "key": "W1", "key_window": false, "workspace": "ws_2",
                   "workspaces": ["ws_2", "ws_4", "ws_1", "ws_gone"], "listed_workspaces": ["ws_2", "ws_1", "ws_gone"]},
                  {"id": "win_2", "key": "W2", "key_window": true, "workspace": "ws_home", "workspaces": ["ws_3"]}],
      "workspaces": [
        {"id": "ws_1", "name": "work", "unread": 2, "screens": [{"panes": [{"tabs": [{"agent_state": "working"}, {"agent_state": null}]}]}]},
        {"id": "ws_2", "name": "deploy", "title": "Deploy", "unread": 0,
         "screens": [{"panes": [{"tabs": [{"agent_state": "working"}]}, {"tabs": [{"agent_state": "blocked"}]}]}]},
        {"id": "ws_3", "name": "other"}, {"id": "ws_4", "name": "another space"}, {"name": "no id"}]}}
    """

    @Test("the surface's window: the workspaces it lists, in its order, the shown one selected, agents' state and unread counts")
    func rows() throws {
        let json = try #require(CmuxJSON(json: Data(Self.text.utf8)))
        let snapshot = try #require(SidebarSnapshot.live(json, window: "W1", chief: Self.chief))
        #expect(snapshot.chief == Self.chief)
        #expect(snapshot.workspaces == [
            // An agent that waits for the person wins over one that works, whichever comes first.
            SidebarEntry(id: "ws_2", title: "Deploy", status: .needsYou, unread: 0),
            SidebarEntry(id: "ws_1", title: "work", status: .working, unread: 2),
        ])
        #expect(snapshot.selected == "ws_2")
    }

    @Test("a window that shows Chief's home, and an older cmux's fields")
    func home() throws {
        let json = try #require(CmuxJSON(json: Data(Self.text.utf8)))
        for window in ["W2", nil] {
            let snapshot = try #require(SidebarSnapshot.live(json, window: window, chief: Self.chief))
            #expect(snapshot.workspaces == [SidebarEntry(id: "ws_3", title: "other", status: .idle, unread: 0)])
            #expect(snapshot.selected == "chief")
        }
    }

    /// Found live (PR 86318): the home workspace showed twice, as Chief and as a last row "Home", so the rows did not
    /// match Cmd-1 to Cmd-9.
    @Test("the home workspace is the Chief row, not a second one")
    func homeIsChief() throws {
        let text = """
        {"topology": {"windows": [{"id": "win_1", "key": "W1", "key_window": true, "workspace": "ws_home", "listed_workspaces": ["ws_1", "ws_home"]}],
          "workspaces": [{"id": "ws_1", "name": "work", "kind": null},
                         {"id": "ws_home", "name": "Home", "kind": "home", "unread": 3, "screens": [{"panes": [{"tabs": [{"agent_state": "working"}]}]}]}]}}
        """
        let json = try #require(CmuxJSON(json: Data(text.utf8)))
        let snapshot = try #require(SidebarSnapshot.live(json, window: "W1", chief: Self.chief))
        #expect(snapshot.entries == [SidebarEntry(id: "chief", title: "Chief", status: .working, unread: 3),
                                     SidebarEntry(id: "ws_1", title: "work", status: .idle, unread: 0)])
        #expect(snapshot.selected == "chief")
        // A click on Chief goes to it.
        #expect(snapshot.home == "ws_home")
    }

    @Test("a reply that is no snapshot, or has no such window, gives no rows")
    func tolerant() throws {
        #expect(SidebarSnapshot.live(["error": "nope"], window: "W1", chief: Self.chief) == nil)
        let json = try #require(CmuxJSON(json: Data(Self.text.utf8)))
        #expect(SidebarSnapshot.live(json, window: "W9", chief: Self.chief) == nil)
    }

    @MainActor @Test("with no access the made-up rows show, and a choice stays in the app")
    func noAccess() {
        let data = CmuxSidebarData(window: "w1")
        var changes = 0
        data.onChange = { changes += 1 }
        data.refresh()
        #expect(!data.isLive)
        #expect(data.snapshot == StaticSidebarData(window: "w1").snapshot)
        data.select("workspace-2")
        #expect(data.snapshot.selected == "workspace-2")
        #expect(changes == 1)
    }

    /// One process serves every window: each surface has its own rows and choice.
    @MainActor @Test("two windows' surfaces do not share a choice")
    func surfacesAreSeparate() throws {
        let cmux = RemoteLayerHelper(name: "test", view: NSView()).cmux
        let access = SampleAccessFollowers()
        let views = try ["w1", "w2"].map { window in
            let surface = SidebarSample.surface(options: SampleArguments(["--cmux-sidebar", "--cmux-window", window]), cmux: cmux, access: access)
            return try #require(surface.view as? SidebarSampleView)
        }
        views[0].data.select("workspace-3")
        #expect(views[0].data.snapshot.selected == "workspace-3")
        #expect(views[1].data.snapshot.selected == "workspace-1")
        // Clear, as cmux's own sidebar is: what cmux draws behind the sidebar shows.
        #expect(views.allSatisfy { $0.layer?.backgroundColor == nil })
    }
}
