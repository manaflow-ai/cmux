import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The cover over the Metal half while a chat's place is pending takes the page's colour in the pane's appearance as
/// it is now (verify on 7ca739a cold launch: the cover kept the dark it was made in over a light page).
@MainActor
@Suite("Metal transcript cover")
struct AgentPaneMetalCoverTests {
    static func color(_ cover: NSView) -> RGBA? {
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let components = cover.layer?.backgroundColor?.converted(to: sRGB, intent: .defaultIntent, options: nil)?
                .components, components.count >= 3 else { return nil }
        return RGBA(Float(components[0]), Float(components[1]), Float(components[2]))
    }

    static func near(_ a: RGBA?, _ b: RGBA) -> Bool {
        guard let a else { return false }
        return abs(a.r - b.r) < 0.01 && abs(a.g - b.g) < 0.01 && abs(a.b - b.b) < 0.01
    }

    /// Made dark, then the pane turns light: the cover turns light with it, and back.
    @Test func theCoverFollowsThePanesAppearance() {
        let presenter = MacAgentPanePresenter()
        let light = presenter.palette(dark: false).background, dark = presenter.palette(dark: true).background
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pane.appearance = NSAppearance(named: .darkAqua)
        let cover = AgentPaneMetalCover { presenter.palette(dark: $0).background }
        pane.addSubview(cover)
        cover.match()
        #expect(Self.near(Self.color(cover), dark))
        pane.appearance = NSAppearance(named: .aqua)
        cover.viewDidChangeEffectiveAppearance()
        #expect(Self.near(Self.color(cover), light))
        #expect(!AgentPaneMetalCover.isDark(cover))
        pane.appearance = NSAppearance(named: .darkAqua)
        cover.viewDidChangeEffectiveAppearance()
        #expect(Self.near(Self.color(cover), dark))
    }
}
#endif
