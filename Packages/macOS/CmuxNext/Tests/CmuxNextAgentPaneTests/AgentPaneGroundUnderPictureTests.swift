import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane

/// SPLIT OPEN review (2026-11-10). The chat's ground (`AgentPaneGround`) is the bottom view of the chat, and its pane's
/// launch image (the chat's last frame after a relaunch, a moved New Tab page's frame) lies under the chat: an opaque
/// ground covered that picture, so a relaunch showed an empty ground until the live page painted. The ground stays out
/// while a picture of the chat stands in below, and paints again when the picture goes.
@MainActor @Suite(.serialized, .closesItsWindows)
struct AgentPaneGroundUnderPictureTests {
    private typealias Kit = AgentPaneNewPaneGroundTests

    @Test(.timeLimit(.minutes(1)))
    func theGroundStaysOutWhileAPictureOfTheChatStandsInBelow() async throws {
        let (view, host, window, scope) = try await Kit().pane(Kit.Case(chromium: false, newTab: true),
                                                              ground: SurfaceBackground(color: Kit.chatGround, opacity: 1))
        defer { withExtendedLifetime(scope) {}; view.page?.close(); window.close() }
        view.standOverPicture()
        let under = try Kit.pixel(of: host, at: CGPoint(x: 200, y: 150))
        #expect(under == Kit.rgb(Kit.window), "the chat's ground paints \(under) over the picture that stands in below it")
        view.pictureBelowWent()
        let after = try Kit.pixel(of: host, at: CGPoint(x: 200, y: 150))
        #expect(after == Kit.rgb(Kit.chatGround), "the ground did not come back when the picture went: \(after)")
    }

    /// Leo, after a relaunch (paraphrased): the loading after restarting is really bad. The page's paint report came
    /// before the window showed the chat, and it brought the opaque ground back over the picture still standing in
    /// below: frames of an empty pane between the picture and the chat (2026-11-30). The ground stays out until the
    /// picture goes, paint or not.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func thePagesPaintKeepsTheGroundOutWhileThePictureStaysBelow(chromium: Bool) async throws {
        let (view, _, window, scope) = try await Kit().pane(Kit.Case(chromium: chromium, newTab: false),
                                                           ground: SurfaceBackground(color: Kit.chatGround, opacity: 1))
        defer { withExtendedLifetime(scope) {}; view.page?.close(); window.close() }
        view.standOverPicture()
        try #require(view.paneGround == nil, "the ground shows over the picture before the page paints")
        view.model.markPainted()
        try #require(view.model.hasPainted)
        #expect(view.paneGround == nil, "the page's paint put the chat's ground over the picture that still stands in below")
        view.pictureBelowWent()
        #expect(view.paneGround != nil, "the ground did not come back when the picture went")
    }
}
