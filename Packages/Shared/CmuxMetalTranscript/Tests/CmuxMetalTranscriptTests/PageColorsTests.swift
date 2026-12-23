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
