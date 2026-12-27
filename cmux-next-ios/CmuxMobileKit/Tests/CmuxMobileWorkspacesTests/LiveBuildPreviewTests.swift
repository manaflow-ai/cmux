#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Which tab Live Build shows as the app, and when it leaves a page to its dev server.
@Suite struct LiveBuildPreviewTests {
    func tab(_ id: String, _ url: String? = nil, kind: WorkspaceTab.Kind = .browser) -> WorkspaceTab {
        WorkspaceTab(id: id, kind: kind, title: id, url: url.flatMap(URL.init(string:)))
    }

    @Test func picksTheAppNeverAPublicPage() {
        let chat = tab("chat", kind: .agent), docs = tab("docs", "https://react.dev/"), app = tab("app", "http://localhost:5173/")
        #expect(LiveBuildPreview.pick([chat, docs], shown: nil, known: ["chat", "docs"]) == nil)
        #expect(LiveBuildPreview.pick([chat, app, docs], shown: nil, known: ["chat", "docs", "app"]) == "app")
        let simulator = tab("sim", kind: .simulator)
        #expect(LiveBuildPreview.pick([chat, simulator], shown: nil, known: ["chat", "sim"]) == "sim")
    }

    @Test func anAppTheAgentOpensTakesOverAndAPageTheAgentReadsDoesNot() {
        let old = tab("old", "http://localhost:3000/"), new = tab("new", "http://localhost:5173/"), docs = tab("docs", "https://react.dev/")
        #expect(LiveBuildPreview.pick([old, docs], shown: "old", known: ["old"]) == "old")
        #expect(LiveBuildPreview.pick([old, new], shown: "old", known: ["old"]) == "new")
    }

    @Test func thePersonsPickStaysUntilItsTabCloses() {
        let app = tab("app", "http://localhost:5173/"), docs = tab("docs", "https://react.dev/")
        #expect(LiveBuildPreview.pick([app, docs], shown: "docs", known: ["app", "docs"]) == "docs")
        #expect(LiveBuildPreview.pick([app], shown: "docs", known: ["app", "docs"]) == "app")
    }

    @Test func aBarePortIsTheMacsLocalhost() {
        #expect(LiveBuildPreview.address("5173")?.absoluteString == "http://localhost:5173")
        #expect(LiveBuildPreview.address(" :8080 ")?.absoluteString == "http://localhost:8080")
        #expect(LiveBuildPreview.address("localhost:3000/a")?.absoluteString == "http://localhost:3000/a")
        #expect(LiveBuildPreview.address("") == nil)
    }

    @Test func aLiveUpdateClientKeepsThePage() {
        #expect(LiveBuildPreview.updatesItself(scripts: ["http://localhost:5173/@vite/client", "http://localhost:5173/src/main.tsx"]))
        #expect(!LiveBuildPreview.updatesItself(scripts: ["http://localhost:8000/app.js"]))
        #expect(!LiveBuildPreview.updatesItself(scripts: [""]))
    }
}
#endif
