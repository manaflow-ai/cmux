#if DEBUG
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The page tells the app the colours of its theme (webviews metalRows/colors.ts), and Metal draws in them. Up to 65217beb Metal had
/// the default themes' own table alone: with another terminal theme its transcript kept white, or near black, under a tinted pane.
@MainActor @Suite("The page's theme in Metal", .serialized)
struct AgentPaneMetalPageColorsTests {
    typealias Reader = AgentPaneMetalPageReaderTests

    private static let rows: [[String: Any]] = [["id": "a", "v": 1, "k": "text", "text": "Rake the beds."], Reader.end]

    private static func colors(dark: Bool, _ roles: [String: [Double]]) -> [String: Any] { ["dark": dark, "roles": roles] }

    private static func post(_ chat: AgentPaneMetalPageReplay, _ n: Int, colors: [String: Any]) throws -> String {
        try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": n, "count": 2, "ops": [Any](), "colors": colors])
    }

    private static func shows(_ color: RGBA, _ hex: UInt32) -> Bool {
        let want = RGBA(hex: hex)
        return abs(color.r - want.r) < 0.001 && abs(color.g - want.g) < 0.001 && abs(color.b - want.b) < 0.001
    }

    private static func page(_ chat: AgentPaneMetalPageReplay, dark: Bool) -> RGBA { chat.side.presenter.palette(dark: dark).background }

    /// A theme's colours are drawn as soon as they come, with no row of the chat changing; what the page leaves out stays, and so
    /// does the theme of the other appearance.
    @Test(.timeLimit(.minutes(1)))
    func aThemeIsDrawnAsItComes() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        await chat.takes(try Reader.whole(Self.rows, session: chat.session, list: 1))
        let light = Self.page(chat, dark: false)
        await chat.takes(try Self.post(chat, 1, colors: Self.colors(dark: true, ["page": [0, 43, 54, 1], "card": [7, 54, 66, 1]])))
        await chat.drawn()
        let after = Self.page(chat, dark: true)
        #expect(Self.shows(after, 0x002B36), "\(after)")
        #expect(Self.page(chat, dark: false) == light)
        chat.side.view.appearance = NSAppearance(named: .darkAqua)
        chat.side.view.refreshPalette()
        #expect(chat.side.view.surface.palette.background == after)
    }

    /// The next opening of a chat draws its kept rows in the theme they had, before its page is there to tell it.
    @Test(.timeLimit(.minutes(1)))
    func keptRowsKeepTheirTheme() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-page-colors-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let session = "page-colors-\(UUID().uuidString)"
        var list = AgentPaneMetalPageList()
        for post in try AgentPaneMetalPageReplay.steps("stopped", session: session)[0].posts {
            _ = list.take(try JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(post.utf8)))
        }
        let theme = MacPageColors(dark: true, roles: ["page": [0, 43, 54, 1]])
        let file = try #require(AgentPaneMetalRowSnapshots.encoded(list.rows, session: session, colors: [theme]))
        try file.write(to: state.appending(path: "kept.json"))
        let kept = AgentPaneMetalRowSnapshots()
        await kept.start(state).value
        #expect(kept.colors == [theme])
        #expect(kept.take(session)?.rows.map(\.id) == list.rows.map(\.id))
        // What a running page said since is newer than any file.
        let now = MacPageColors(dark: true, roles: ["page": [1, 2, 3, 1]])
        kept.wear(now)
        #expect(kept.colors == [now])
    }
}
#endif
