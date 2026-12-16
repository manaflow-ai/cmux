#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A workspace kept warm between pushes keeps its chats' transcripts (`ChatTranscriptKeeper`): the
/// next push takes the controller its chat was left with instead of building the collection view,
/// its rows and their heights in the push's first frame (warm open's worst frame 141-153 ms to
/// 114-133 ms on the chat bench). These pin when a kept transcript is handed out.
@MainActor
@Suite struct ChatTranscriptKeeperTests {
    private func controller(_ surface: AgentChatSurface, placement: ChatDockPlacement = .external) -> ChatTranscriptController {
        ChatTranscriptController(placement: placement, surface: surface, store: AgentChatStore(source: SmoothChatTests.Silent()),
                                 empty: AnyView(EmptyView()), dock: nil, jump: nil)
    }

    @Test func aTranscriptNoPageShowsIsHandedBack() {
        let keeper = ChatTranscriptKeeper()
        let surface = AgentChatSurface()
        let kept = controller(surface)
        keeper.keep(kept)
        #expect(keeper.take(surface, placement: .external) === kept)
    }

    /// Two pages of one chat at once (a page beside the one on screen) never share a controller.
    @Test func aTranscriptOnAPageIsNotHandedOut() {
        let keeper = ChatTranscriptKeeper()
        let surface = AgentChatSurface()
        let kept = controller(surface)
        keeper.keep(kept)
        let parent = UIViewController()
        parent.addChild(kept)
        #expect(keeper.take(surface, placement: .external) == nil)
        kept.removeFromParent()
        #expect(keeper.take(surface, placement: .external) === kept)
    }

    @Test func anotherChatOrPlacementBuildsItsOwn() {
        let keeper = ChatTranscriptKeeper()
        let surface = AgentChatSurface()
        keeper.keep(controller(surface))
        #expect(keeper.take(AgentChatSurface(), placement: .external) == nil)
        #expect(keeper.take(surface, placement: .owned) == nil)
    }

    /// A closed tab's chat lets its transcript go (`WorkspaceTabsSource.shownAgain`).
    @Test func aClosedChatsTranscriptGoes() {
        let keeper = ChatTranscriptKeeper()
        let open = AgentChatSurface()
        let closed = AgentChatSurface()
        keeper.keep(controller(open))
        keeper.keep(controller(closed))
        #expect(keeper.count == 2)
        keeper.keepOnly([open])
        #expect(keeper.count == 1)
        #expect(keeper.take(closed, placement: .external) == nil)
        #expect(keeper.take(open, placement: .external) != nil)
    }

    /// The surface points to its keeper weakly: a dropped source frees its transcripts.
    @Test func theSurfaceDoesNotHoldItsKeeper() {
        let surface = AgentChatSurface()
        var keeper: ChatTranscriptKeeper? = ChatTranscriptKeeper()
        surface.transcriptKeeper = keeper
        keeper?.keep(controller(surface))
        weak var gone = keeper
        keeper = nil
        #expect(gone == nil)
        #expect(surface.transcriptKeeper == nil)
    }
}
#endif
