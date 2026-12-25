@testable import CmuxNextDaemon
import Foundation
import Testing

/// Saved window projections are fixtures because they are the contract between NEXT builds.
/// These cover the additive fields used by the Dock and Chief panel as well as the older
/// sidebar spelling that shipped before the current projection shape.
@Suite struct WindowStateMigrationTests {
    private struct Fixture {
        let name: String
        let schemaVersion: UInt32
        let json: String
    }

    private static let fixtures = [
        Fixture(name: "nightly", schemaVersion: 1, json: #"""
        {"windows":[{"id":"nightly-window","workspace_key":"nightly-ws","workspace_keys":["nightly-ws"],"frame":{"x":12,"y":24,"width":1200,"height":800},"sidebar_width":248,"sidebar_hidden":false,"selected_tabs":{"pane-1":"tab-2"},"focused_pane":"pane-1","docks":[{"workspace_key":"nightly-dock","edge":"right","extent_permille":320,"mode":"stacked","hidden":false,"hide_tab_bar":true}],"dock_orientation":"rowMajor","stage_key":"nightly-ws","chief_panel":{"open":true,"placement":"floating","frame":[0.1,0.2,0.7,0.8],"extent_permille":460}}],"collapsed_groups":{"group":false},"agent_tabs":{"pane-1":[{"id":"chat-1","session":"acpmux-1"}]}}
        """#),
        Fixture(name: "rc", schemaVersion: 1, json: #"""
        {"windows":[{"id":"rc-window","workspace_key":"rc-ws","workspace_keys":["rc-ws"],"frame":{"x":80,"y":90,"width":900,"height":640},"sidebar_collapsed":true,"selected_tabs":{"pane-rc":"tab-rc"},"docks":[{"workspace_key":"rc-dock","edge":"bottom","extent":280}],"stage_key":"rc-dock"}]}
        """#),
        Fixture(name: "next", schemaVersion: 0, json: #"""
        {"windows":[{"id":"next-window","workspace_key":"next-ws","workspace_keys":["next-ws"],"frame":{"x":1,"y":2,"width":700,"height":500},"selected_tabs":{"pane-next":"tab-next"},"chief_panel":{"open":true,"placement":"right","frame":[0,0,0.5,1],"extent_permille":380}}],"last_frame":{"x":1,"y":2,"width":700,"height":500},"last_display":"display-1"}
        """#),
    ]

    @Test func olderNextFixturesPreserveDockTabsChatAndGeometry() throws {
        for fixture in Self.fixtures {
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(fixture.json.utf8))
            let document = try WindowStateDocument.decodePersisted(storedSchemaVersion: fixture.schemaVersion, projection: value)
            #expect(document.windows.count == 1, "fixture \(fixture.name) lost its window")
            let window = try #require(document.windows.first)
            #expect(window.id == "\(fixture.name)-window")
            #expect(window.frame?.width == (fixture.name == "nightly" ? 1200 : fixture.name == "rc" ? 900 : 700))
            #expect(window.selectedTabs.isEmpty == false)
            if fixture.name != "next" { #expect(window.docks?.isEmpty == false) }
            if fixture.name == "nightly" {
                #expect(window.chiefPanel != nil)
                #expect(window.docks?.first?.hidesTabBar == true)
                #expect(window.docks?.first?.extentPermille == 320)
                #expect(window.chiefPanel?.frame == [0.1, 0.2, 0.7, 0.8])
                #expect(window.chiefPanel?.extentPermille == 460)
                #expect(document.legacyAgentTabs["pane-1"]?.first?.id == "chat-1")
            }
        }
    }

    @Test func malformedSavedProjectionIsReported() throws {
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"windows":[{"id":42}]}"#.utf8))
        #expect(throws: WindowStateDocument.PersistenceError.self) {
            try WindowStateDocument.decodePersisted(storedSchemaVersion: 1, projection: value)
        }
    }
}
