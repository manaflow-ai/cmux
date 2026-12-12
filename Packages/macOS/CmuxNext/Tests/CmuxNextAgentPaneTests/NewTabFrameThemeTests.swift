import AppKit
import CmuxNextSettings
@testable import CmuxNextAgentPane
import Testing
import WebKit

/// A spare's cover is only ever shown in the theme and size it was taken in (Leo, 2026-12-09: "opening new tab
/// under load i see unthemed empty compoer for a brief second / opening new workspaces it shifts the composer a
/// little bit and flickers and there's the same unthemed flicker"). A New Tab spare parks in one workspace's
/// theme and opens in another's: a picture of it in the old theme, or at another size, is never shown as-is
/// (the move covers with a picture in the new theme, or holds the page hidden until it painted re-themed).
@MainActor
struct NewTabFrameThemeTests {
    private static let size = CGSize(width: 1000, height: 800), other = CGSize(width: 500, height: 400)

    private static func picture(_ size: CGSize, theme: String?) -> AgentPagePicture {
        var picture = AgentPagePicture(image: NSImage(size: size), page: CGRect(origin: .zero, size: size), pane: size)
        picture.theme = theme
        return picture
    }

    @Test func theAppsFrameOfAnotherThemeIsNeverShown() {
        let frames = AgentPaneNewTabFrame(), dark = Self.picture(Self.size, theme: "dark-blue")
        frames.store(dark, appearance: .darkAqua, generation: frames.generation)
        #expect(frames.picture(size: Self.size, appearance: .darkAqua, theme: "dark-blue")?.image === dark.image)
        #expect(frames.picture(size: Self.size, appearance: .darkAqua, theme: "dark-green") == nil)
        #expect(frames.image(size: Self.size, appearance: .darkAqua, theme: "dark-green") == nil)
        #expect(frames.cover(size: Self.size, appearance: .darkAqua, theme: "dark-green") == nil)
        #expect(frames.picture(size: Self.other, appearance: .darkAqua, theme: "dark-blue") == nil)
    }

    @Test func aFrameForEachThemeIsKeptSideBySide() {
        let frames = AgentPaneNewTabFrame()
        let blue = Self.picture(Self.size, theme: "blue"), green = Self.picture(Self.size, theme: "green")
        frames.store(blue, appearance: .darkAqua, generation: frames.generation)
        frames.store(green, appearance: .darkAqua, generation: frames.generation)
        #expect(frames.picture(size: Self.size, appearance: .darkAqua, theme: "blue")?.image === blue.image)
        #expect(frames.picture(size: Self.size, appearance: .darkAqua, theme: "green")?.image === green.image)
    }

    @Test func aSparesOwnPictureOfAnotherThemeOrSizeIsNeverShown() {
        let redraw = AgentPageRedraw(webView: WKWebView())
        let generation = AgentPaneNewTabFrame.shared.generation
        redraw.remembered = (Self.picture(Self.size, theme: "blue"), .darkAqua, generation)
        #expect(redraw.takeRememberedFrame(size: Self.size, appearance: .darkAqua, theme: "green") == nil)
        redraw.remembered = (Self.picture(Self.size, theme: "blue"), .darkAqua, generation)
        #expect(redraw.takeRememberedFrame(size: Self.other, appearance: .darkAqua, theme: "blue") == nil)
        redraw.remembered = (Self.picture(Self.size, theme: "blue"), .darkAqua, generation)
        #expect(redraw.takeRememberedFrame(size: Self.size, appearance: .darkAqua, theme: "blue") != nil)
    }

    @Test func thePageGetsItsThemeAtDocumentStart() {
        let script = AgentPanePageHost.bootThemeScript(.object(["isDark": .bool(true), "text": .string("#c9cacb")]))
        #expect(script?.hasPrefix("window.__cmuxAgentTheme={") == true)
        #expect(script?.contains("\"text\":\"#c9cacb\"") == true)
        #expect(AgentPanePageHost.bootThemeScript(nil) == nil)
        #expect(AgentPanePageHost.bootThemeScript(.string("dark")) == nil)
    }
}
