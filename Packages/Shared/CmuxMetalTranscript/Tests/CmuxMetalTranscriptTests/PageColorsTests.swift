#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// The transcript in a theme its page told (``MacPageColors``) instead of the default ones.
@MainActor @Suite("The page's colours")
struct PageColorsTests {
    static func near(_ color: RGBA, _ hex: UInt32) -> Bool {
        FindTests.near(SIMD4(color.r, color.g, color.b, color.a), hex)
    }

    /// Each colour is the page's where it told one and the default theme's where it did not, and a selection is fit to what the
    /// theme puts under it, in its own colour.
    @Test func aThemeTakesOverTheColoursItNames() throws {
        let presenter = MacAgentPanePresenter()
        let plain = presenter.palette(dark: true)
        let roles: [String: [Double]] = ["page": [0, 43, 54, 1], "text": [131, 148, 150, 1], "card": [7, 54, 66, 1], "linkLine": [38, 139, 210, 0.4],
                                         "selection": [88, 110, 117, 1], "bubble": [1, 2], "unheard": [1, 2, 3, 1]]
        let first = presenter.setColors(MacPageColors(dark: true, roles: roles)), again = presenter.setColors(MacPageColors(dark: true, roles: roles))
        #expect(first && !again)
        let palette = presenter.palette(dark: true)
        #expect(Self.near(palette.background, 0x002B36) && Self.near(palette[.background], 0x002B36))
        #expect(Self.near(palette[MacColor.text.index], 0x839496) && Self.near(palette[MacColor.card.index], 0x073642))
        #expect(Self.near(palette[MacColor.linkLine.index], 0x268BD2) && palette[MacColor.linkLine.index].a == 0.4)
        #expect(palette[MacColor.bubble.index] == plain[MacColor.bubble.index] && palette[MacColor.link.index] == plain[MacColor.link.index])
        #expect(Self.near(palette[.selection], 0x30444B), "\(palette[.selection])")
        #expect(presenter.palette(dark: false).background == MacAgentPanePresenter().palette(dark: false).background)
    }

    /// What the page tells that the app has no colour of its own for yet (it keeps them aside): a table's tools and inline
    /// code in a bubble, which it draws in `codeActions` and `inlineCodeBackground`.
    static let pageOnly: Set<String> = ["page", "selection", "tableTools", "bubbleCodeBackground"]

    /// The default themes' colours as the page resolves them (`Packages/macOS/CmuxNext/Tests/Fixtures/MetalTranscript/page-colors.json`,
    /// which webviews `test/metal-colors.browser.test.ts` records in WebKit): the tables here draw each within 1/255 of it.
    /// The selection is the theme's own there, which the tables fit, so it is left out.
    @Test(arguments: [false, true]) func theDefaultTablesAreThePagesColours(dark: Bool) throws {
        let packages = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: packages.appending(path: "macOS/CmuxNext/Tests/Fixtures/MetalTranscript/page-colors.json"))
        let page = try #require(try JSONDecoder().decode([String: [String: [Double]]].self, from: data)[dark ? "dark" : "light"])
        let palette = MacAgentPanePalette.palette(dark: dark, selection: RGBA(0, 0, 0, 0))
        let names = Dictionary(uniqueKeysWithValues: MacColor.allCases.map { (String(describing: $0), $0) })
        var off: [String: String] = [:]
        for (name, color) in page where name != "selection" {
            let role = names[name]
            #expect(role != nil || Self.pageOnly.contains(name), "\(name) is no colour")
            guard let drawn = name == "page" ? palette.background : role.map({ palette[$0.index] }) else { continue }
            let channels = [drawn.r, drawn.g, drawn.b, drawn.a].map { Double($0) * 255 }
            let wanted = [color[0], color[1], color[2], color[3] * 255]
            guard zip(channels, wanted).contains(where: { abs($0 - $1) > 1 }) else { continue }
            off[name] = "page \(wanted.map { ($0 * 10).rounded() / 10 }), table \(channels.map { ($0 * 10).rounded() / 10 })"
        }
        let told = off.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        #expect(off.isEmpty, "\(off.count) colours more than 1/255 off the page's:\n\(told)")
    }

    /// A view that is on screen draws in them after a refresh, its rows laid out as they were.
    @Test func aViewWearsThem() throws {
        let presenter = MacAgentPanePresenter()
        let view = try #require(MetalTranscriptNSView(presenter: presenter))
        view.appearance = NSAppearance(named: .darkAqua)
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems([FindTests.text("a", "Rake the beds.")])
        let before = FindTests.draw(view).letters
        presenter.setColors(MacPageColors(dark: true, roles: ["text": [131, 148, 150, 1]]))
        view.refreshPalette()
        let after = FindTests.draw(view).letters
        #expect(!after.isEmpty && after.map(\.rect) == before.map(\.rect))
        #expect(after.allSatisfy { FindTests.near($0.color, 0x839496) } && !before.contains { FindTests.near($0.color, 0x839496) })
    }
}
#endif
