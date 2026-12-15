import CoreGraphics
import Foundation
@testable import CmuxNextAgentPane
import CmuxNextPalette
import CmuxNextSettings
import Testing

struct AgentProjectPaletteTests {
    @Test func decodesAProjectPageAndMapsItsRowActivation() throws {
        let params = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {
          "id": "opening", "push": true,
          "model": {
            "page": "github", "title": "Add project", "placeholder": "Search repositories",
            "scope": {"label": "GitHub", "icon": "github"}, "query": "api",
            "rows": [
              {"id": "acme/api", "label": "acme/api", "icon": "github", "status": "Private", "enabled": true},
              {"id": "notice", "label": "Loading", "enabled": false}
            ]
          }
        }
        """#.utf8))
        let request = try #require(AgentProjectPaletteRequest(method: "projectPalette.update", params: params))
        guard case .update(let page, true) = request.operation else {
            Issue.record("Expected a page update")
            return
        }
        #expect(page.scope?.label == "GitHub")
        #expect(page.rows.first?.status == "Private")
        let pick = try #require(page.rows.first?.activation(in: page.page, query: page.query))
        #expect(pick.payload(session: request.id) == .object([
            "session": .string("opening"), "type": .string("pick"), "page": .string("github"), "id": .string("acme/api")
        ]))
        #expect(page.rows.last?.activation(in: page.page, query: page.query) == nil)
    }

    @Test func mapsTheURLFieldAndBackToTheirTextEvents() throws {
        let row = try JSONDecoder().decode(AgentProjectPalettePage.Row.self, from: Data(#"""
        {"id": "submit", "label": "Clone", "enabled": true}
        """#.utf8))
        let url = "https://example.com/owner/project.git"
        let submit = try #require(row.activation(in: .url, query: url))
        #expect(submit.payload(session: "a") == .object([
            "session": .string("a"), "type": .string("submit"), "page": .string("url"), "text": .string(url)
        ]))
        #expect(AgentProjectPaletteEvent.back(.machines, "mac").payload(session: "a") == .object([
            "session": .string("a"), "type": .string("back"), "page": .string("machines"), "text": .string("mac")
        ]))
    }

    @Test func rejectsAnExtraFolderPage() throws {
        let params = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {
          "id": "opening", "push": true,
          "model": {
            "page": "extra", "title": "Add project", "placeholder": "Search folders",
            "scope": {"label": "Folder", "icon": "folder"}, "query": "", "rows": []
          }
        }
        """#.utf8))
        #expect(AgentProjectPaletteRequest(method: "projectPalette.update", params: params) == nil)
    }

    @Test func decodesAnchorRectAndSideOnShow() throws {
        let params = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {
          "id": "opening",
          "anchor": {"left": 120, "top": 740, "right": 230, "bottom": 764, "side": "top"},
          "model": {
            "page": "add", "title": "Add project", "placeholder": "Search sources",
            "query": "",
            "rows": [
              {"id": "github", "label": "GitHub repository", "icon": "github", "enabled": true}
            ]
          }
        }
        """#.utf8))
        let request = try #require(AgentProjectPaletteRequest(method: "projectPalette.show", params: params))
        guard case .show(let page, let anchor) = request.operation else {
            Issue.record("Expected a show operation")
            return
        }
        #expect(page.page == .add)
        #expect(anchor == AgentProjectPaletteAnchor(left: 120, top: 740, right: 230, bottom: 764, side: .top))
    }

    @Test func omitsAnchorWhenNotSupplied() throws {
        let params = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {
          "id": "opening",
          "model": {
            "page": "add", "title": "Add project", "placeholder": "Search sources",
            "query": "",
            "rows": []
          }
        }
        """#.utf8))
        let request = try #require(AgentProjectPaletteRequest(method: "projectPalette.show", params: params))
        guard case .show(_, let anchor) = request.operation else {
            Issue.record("Expected a show operation")
            return
        }
        #expect(anchor == nil)
    }

    @MainActor @Test func convertsViewportAnchorIntoViewLocalPlacement() throws {
        let anchor = AgentProjectPaletteAnchor(left: 100, top: 700, right: 220, bottom: 724, side: .top)
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)

        let unflipped = try #require(ProjectPaletteBridge.placement(for: anchor, bounds: bounds, isFlipped: false, zoom: 1))
        #expect(unflipped.side == .above)
        #expect(unflipped.rectInView == CGRect(x: 100, y: 76, width: 120, height: 24))

        let flipped = try #require(ProjectPaletteBridge.placement(for: anchor, bounds: bounds, isFlipped: true, zoom: 1))
        #expect(flipped.side == .above)
        #expect(flipped.rectInView == CGRect(x: 100, y: 700, width: 120, height: 24))

        let bottomAnchor = AgentProjectPaletteAnchor(left: 80, top: 40, right: 160, bottom: 60, side: .bottom)
        let zoomed = try #require(ProjectPaletteBridge.placement(for: bottomAnchor, bounds: bounds, isFlipped: false, zoom: 1.5))
        #expect(zoomed.side == .below)
        #expect(zoomed.rectInView == CGRect(x: 120, y: 710, width: 120, height: 30))
    }
}
