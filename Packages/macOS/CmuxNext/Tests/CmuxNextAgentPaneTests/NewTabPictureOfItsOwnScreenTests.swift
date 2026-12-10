#if DEBUG
import AppKit
@testable import CmuxNextAgentPane
import Testing

/// The kept New Tab pictures were kept by pane size, look and what the chat list and the picked model were, not by
/// the screen their page drew. The parked spare follows the focused pane's folder, so a picture taken in one folder
/// was drawn under the address row of a page of another folder: that folder's chip, until the page painted, and the
/// hand-over moved it (2026-12-08, read from the code after the pictures under a row began to be kept).
///
/// A picture is kept with its page's screen, and a page is given only a picture of its own screen
/// (``AgentPaneNewTab/drawsSameScreen(as:)``, the rule a parked spare's adoption already goes by).
@MainActor @Suite
struct NewTabPictureOfItsOwnScreenTests {
    private static let pane = CGSize(width: 900, height: 640)
    /// The page's web contents in that pane: under an address row.
    private static let place = CGRect(x: 0, y: 40, width: 900, height: 600)

    private func page(in folder: String) -> AgentPaneNewTab { AgentPaneNewTab(kind: .agent, cwd: folder) }

    private func picture() -> AgentPagePicture {
        AgentPagePicture(image: NSImage(size: Self.place.size), page: Self.place, pane: Self.pane)
    }

    @Test func aPageIsGivenOnlyAPictureOfItsOwnScreen() {
        let frames = AgentPaneNewTabFrame()
        let here = page(in: "/work/here"), there = page(in: "/work/there")
        let kept = picture()
        frames.store(kept, appearance: .darkAqua, generation: frames.generation, screen: here)

        // The next press's page in the same folder: its own input token, its own warm list, other places in its bar.
        var again = here
        (again.inputToken, again.warm) = ("press-2", "[]")
        again.omnibar.folders = ["/work/elsewhere"]
        #expect(frames.cover(size: Self.pane, appearance: .darkAqua, screen: again)?.image === kept.image,
                "a page of the same screen found no picture: the token, the warm list and the bar's places are not the screen")
        #expect(frames.cover(size: Self.pane, appearance: .darkAqua, screen: there) == nil,
                "a page of another folder was given this folder's picture")
        #expect(frames.report["cover_kept"] == 1)
        #expect(frames.report["cover_none"] == 1)
        #expect(frames.report["cover_screen"] == 1, "the miss is not counted as another screen's picture")
        // A size with no picture at all is a plain miss.
        #expect(frames.cover(size: CGSize(width: 500, height: 400), appearance: .darkAqua, screen: here) == nil)
        #expect(frames.report["cover_none"] == 2)
        #expect(frames.report["cover_screen"] == 1)
    }

    @Test func eachScreenKeepsItsOwnPictureAtOneSize() {
        let frames = AgentPaneNewTabFrame()
        let here = page(in: "/work/here"), there = page(in: "/work/there")
        let (ofHere, ofThere) = (picture(), picture())
        frames.store(ofHere, appearance: .darkAqua, generation: frames.generation, screen: here)
        frames.store(ofThere, appearance: .darkAqua, generation: frames.generation, screen: there)
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua, screen: here)?.image === ofHere.image,
                "the picture of the folder before went when another folder's was kept at the same size")
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua, screen: there)?.image === ofThere.image)
        #expect(frames.report["kept"] == 2)

        // A newer picture of a screen replaces that screen's only.
        let newer = picture()
        frames.store(newer, appearance: .darkAqua, generation: frames.generation, screen: here)
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua, screen: here)?.image === newer.image)
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua, screen: there)?.image === ofThere.image)
        #expect(frames.report["kept"] == 2)
        // A caller with no page of its own asks whether any is kept: the newest.
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua)?.image === newer.image)
    }

    @Test func aPictureKeptWithNoScreenStandsForAny() {
        let frames = AgentPaneNewTabFrame()
        let whole = NSImage(size: Self.pane)
        frames.store(whole, size: Self.pane, appearance: nil, generation: frames.generation)
        #expect(frames.image(size: Self.pane, appearance: nil, screen: page(in: "/work/here")) === whole)
        #expect(frames.report["cover_screen"] == 0)
    }

    @Test func theKeptScreenHoldsNoChatListAndNoPlacesOfTheBar() {
        var given = page(in: "/work/here")
        (given.inputToken, given.warm) = ("press-1", String(repeating: "x", count: 4096))
        given.omnibar.folders = ["/work/a", "/work/b"]
        let key = given.screenKey
        #expect(key.inputToken == nil && key.warm == nil && key.omnibar == AgentPaneOmnibar())
        #expect(key.drawsSameScreen(as: given) && given.drawsSameScreen(as: key))
    }
}
#endif
