@testable import CmuxNextAgentPane
import Foundation
import Testing

/// Leo 2026-12-16: the Open ▾ menu's "cmux browser" row should just have the app icon. The browser
/// list carries the running build's own icon, from the same cached source as every browser's, and
/// still never offers this app as a browser to open in.
@MainActor @Suite struct AgentPaneBrowserOwnIconTests {
    private final class Apps: AgentPaneBrowserApps {
        var asked: [String] = []
        let pngs: [String: Data]
        init(_ pngs: [String: Data]) { self.pngs = pngs }
        func applications() -> [URL] { [URL(fileURLWithPath: "/Applications/cmux NIGHTLY.app"), URL(fileURLWithPath: "/Applications/Safari.app")] }
        func displayName(of app: URL) -> String { app.deletingPathExtension().lastPathComponent }
        func iconPNG(of app: URL) -> Data? { asked.append(app.path); return pngs[app.path] }
        func open(_ url: URL, withApplicationAt app: URL) {}
    }

    @Test func listsOwnIconButNeverOffersOwnApp() {
        let own = URL(fileURLWithPath: "/Applications/cmux NIGHTLY.app")
        let apps = Apps([own.path: Data([1, 2, 3]), "/Applications/Safari.app": Data([4])])
        let choices = AgentPaneBrowserChoices()
        choices.ownBundle = own
        #expect(choices.list(from: apps).map { $0["name"] } == ["Safari"])
        #expect(choices.ownIcon(from: apps) == "data:image/png;base64," + Data([1, 2, 3]).base64EncodedString())
        let reply = choices.reply(from: apps)
        #expect((reply["browsers"] as? [[String: String]])?.map { $0["name"] } == ["Safari"])
        #expect(reply["cmuxIcon"] as? String == choices.ownIcon(from: apps))
    }

    @Test func noOwnIconWithoutABundleOrPNG() {
        let choices = AgentPaneBrowserChoices()
        choices.ownBundle = nil
        #expect(choices.ownIcon(from: Apps([:])) == nil)
        choices.ownBundle = URL(fileURLWithPath: "/Applications/cmux.app")
        #expect(choices.ownIcon(from: Apps([:])) == nil)
        #expect(choices.reply(from: Apps([:]))["cmuxIcon"] == nil)
    }
}
