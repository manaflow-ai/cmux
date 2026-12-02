#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// The agent chat's transcript runs on PagedList (`.up`, `PagedListEngineList`): a reader scrolled up
/// keeps the row they read while new turns land below, and those turns count as unseen until the
/// reader is back on the newest one.
@MainActor
@Suite(.serialized) struct ChatTranscriptPagedListTests {
    struct Transcript {
        let controller: ChatTranscriptController
        let store: AgentChatStore
        let surface: AgentChatSurface
        let scroll: UIScrollView
        let window: UIWindow

        func settle() {
            for _ in 0 ..< 8 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                controller.view.layoutIfNeeded()
                CATransaction.flush()
            }
        }

        /// The window y of the first row whose top is under the reader's top edge.
        func reading() -> (id: String, y: CGFloat)? {
            let list = controller.transcriptList
            let top = scroll.contentOffset.y + scroll.adjustedContentInset.top
            for id in list.visibleRowIDs {
                guard let cell = list.cell(for: id), cell.frame.minY >= top - 0.5 else { continue }
                return (id, cell.frame.minY - scroll.contentOffset.y)
            }
            return nil
        }
    }

    func transcript() throws -> Transcript {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<60).flatMap { SmoothChatTests.turn($0) }))
        let surface = AgentChatSurface()
        let controller = ChatTranscriptController(
            placement: .owned, surface: surface, store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        for _ in 0 ..< 100 where scroll.contentSize.height < 4000 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            controller.view.layoutIfNeeded()
        }
        try #require(scroll.contentSize.height >= 4000, "content measured \(scroll.contentSize.height)")
        return Transcript(controller: controller, store: store, surface: surface, scroll: scroll, window: window)
    }

    @Test func theTranscriptIsAPagedList() throws {
        let transcript = try transcript()
        defer { transcript.window.isHidden = true }
        #expect(transcript.scroll is PagedListCollectionView)
    }

    @Test func newTurnsBelowAReaderScrolledUpMoveNothingAndCountAsUnseen() throws {
        let transcript = try transcript()
        defer { transcript.window.isHidden = true }
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height / 2, animated: false)
        transcript.settle()
        #expect(!transcript.surface.following)
        let before = try #require(transcript.reading())
        transcript.store.apply(.batch((60..<63).flatMap { SmoothChatTests.turn($0) }))
        transcript.settle()
        let after = try #require(transcript.controller.transcriptList.cell(for: before.id))
        let moved = (after.frame.minY - transcript.scroll.contentOffset.y) - before.y
        #expect(abs(moved) <= 0.5, "the row being read moved \(moved) pt")
        #expect(transcript.controller.transcriptList.newest.unseen > 0, "turns that landed below the reader count")
        transcript.controller.scrollTranscript(toTop: false, animated: false)
        transcript.settle()
        #expect(transcript.controller.transcriptList.newest.unseen == 0, "back on the newest turn nothing is unseen")
    }
}
#endif
