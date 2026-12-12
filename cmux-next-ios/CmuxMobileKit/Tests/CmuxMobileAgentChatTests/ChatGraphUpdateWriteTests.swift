#if os(iOS) && DEBUG
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// TestFlight 1.2.0 (20261210194441) aborted on Aziz's iPhone 17 Pro Max (2026-12-10 13:08:34 PST,
/// SIGABRT, `AG::precondition_failure` in `AG::Graph::value_set`) on a tap on Send, 64 ms after the
/// last key of a draft, with the reader scrolled up. From the symbolicated report:
///
/// 1. Send brings the reader down (`AgentChatSurface.sentPrompt`), and
///    `ChatTranscriptController.updateJump` hides the jump button:
///    `withAnimation { surface.showJump = false }`.
/// 2. `showJump` is observed, so the write announces itself first (Observation's `willSet`), and
///    SwiftUI flushes an animated transaction there and then: a graph update, inside the write.
/// 3. The composer's height was still on its spring, so that update set `DrawnHeightReporter`'s
///    `animatableData`, which hands the frame's height to the transcript (`stackHeightFrame`).
/// 4. The transcript re-laid its insets and ran `updateJump` again. `showJump` still read `true`
///    (step 1 had not stored yet), so it wrote the button's state a second time, now inside
///    SwiftUI's graph update. SwiftUI flushed that one too and AttributeGraph aborted.
///
/// The rule the fix keeps (`ChatGraphUpdate`): inside SwiftUI's graph update the transcript tells
/// SwiftUI nothing; what it has to tell waits for the update to end.
///
/// Observation stands in for SwiftUI here: its `willSet` is where SwiftUI ran the update in the
/// crash, and a tracked read is what a view's body holds. The abort itself needs SwiftUI to flush
/// inside that `willSet` with an animation running, which a test host's display link does not
/// give reliably (tried, 2026-12-10: it passed on the broken build), so no test waits for it.
@MainActor
@Suite(.serialized) struct ChatGraphUpdateWriteTests {
    @MainActor
    struct Chat {
        let controller: ChatTranscriptController
        let surface: AgentChatSurface
        let window: UIWindow

        func frames(_ count: Int) {
            for _ in 0 ..< count {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                controller.view.layoutIfNeeded()
            }
        }

        /// The stack's drawn height, handed over as SwiftUI does it: by setting the reporter's
        /// `animatableData`, which runs the report inside the graph update.
        func report(_ height: CGFloat) {
            let surface = surface
            var reporter = DrawnHeightReporter(height: 0) { height in
                surface.drawnStackHeight = height
                surface.stackHeightFrame?(height)
            }
            reporter.animatableData = height
        }

        /// The main queue's next turn: where a change that waited for the update is made.
        func afterTheUpdate() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
    }

    final class Count: @unchecked Sendable {
        var value = 0
    }

    /// A pushed chat, taller than the screen, with the reader on its first turn: the jump button
    /// shows and the chat does not follow.
    func scrolledUpChat() throws -> Chat {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0 ..< 30).flatMap { SmoothChatTests.turn($0) }))
        let surface = AgentChatSurface()
        let controller = ChatTranscriptController(
            placement: .owned, surface: surface, store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)),
            jump: AnyView(AgentChatJumpButton(surface: surface))
        )
        controller.reducesMotion = { true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        let chat = Chat(controller: controller, surface: surface, window: window)
        // The list lays its rows out over later turns of the run loop.
        for _ in 0 ..< 100 where scroll.contentSize.height < 2000 { chat.frames(1) }
        try #require(scroll.contentSize.height >= 2000, "content measured \(scroll.contentSize.height)")
        try #require(surface.stackHeightFrame != nil, "the transcript takes the stack's drawn height")
        surface.stackHeightFrame?(120)
        chat.frames(2)
        controller.scrollTranscript(toTop: true, animated: false)
        chat.frames(6)
        try #require(surface.showJump, "scrolled to the first turn, the jump button shows")
        try #require(!surface.following, "scrolled to the first turn, the chat does not follow")
        return chat
    }

    /// How often SwiftUI would be told of a change to the jump button, the follow or the resting
    /// stack while `body` runs: 0 or 1 (one tracked read hears of one change).
    func told(of surface: AgentChatSurface, during body: () -> Void) -> Int {
        let count = Count()
        withObservationTracking {
            _ = (surface.showJump, surface.following, surface.restingStack)
        } onChange: {
            count.value += 1
        }
        body()
        return count.value
    }

    /// The crash, step by step: the update SwiftUI runs inside the jump button's own write
    /// (step 2) sets the reporter's `animatableData` (step 3). The transcript must tell SwiftUI
    /// nothing from there (step 4).
    @Test func aHeightReportInsideTheJumpButtonsOwnWriteTellsSwiftUINothing() async throws {
        let chat = try scrolledUpChat()
        defer { chat.window.isHidden = true }
        let surface = chat.surface
        let announced = Count()
        let toldInside = Count()
        withObservationTracking {
            _ = surface.showJump
        } onChange: {
            // Observation's `willSet`: `showJump` still reads `true` here, as it did for the
            // transcript in the crash. A write made in here announces itself here again.
            MainActor.assumeIsolated {
                announced.value += 1
                guard announced.value == 1 else { return }
                toldInside.value = told(of: surface) { chat.report(180) }
            }
        }
        // Send, with the reader scrolled up (`ChatPromptSentAction` calls this).
        surface.sentPrompt()
        #expect(announced.value == 1,
                "the jump button's state was written \(announced.value) times by one Send: the second write is inside the first, in SwiftUI's graph update (the abort)")
        #expect(toldInside.value == 0, "a height report inside SwiftUI's graph update told SwiftUI of a change (the abort)")
        #expect(!surface.showJump, "the reader is on the newest turn: no jump button")
        await chat.afterTheUpdate()
        chat.frames(2)
        #expect(!surface.showJump, "the change that waited for the update changes nothing: the button stays hidden")
        #expect(surface.following, "the chat follows its newest turn")
    }

    /// A report that hides the jump button by itself (no write around it): the button's state is
    /// written after the update, not in it.
    @Test func aHeightReportThatHidesTheJumpButtonWritesItAfterTheUpdate() async throws {
        let chat = try scrolledUpChat()
        defer { chat.window.isHidden = true }
        let surface = chat.surface
        // The chat follows again (a chase to the newest turn), and the button has not heard yet.
        surface.following = true
        try #require(surface.showJump)
        let inside = told(of: surface) { chat.report(180) }
        #expect(inside == 0, "the report told SwiftUI of a change inside its graph update")
        #expect(surface.showJump, "the write waits for the update to end")
        await chat.afterTheUpdate()
        #expect(!surface.showJump, "after the update the jump button is hidden: the chat follows its newest turn")
    }

    /// The transcript's `updateUIViewController` runs inside SwiftUI's graph update too: a chat
    /// that became empty there hides the jump button after the update.
    @Test func aControllerUpdateThatHidesTheJumpButtonWritesItAfterTheUpdate() async throws {
        let chat = try scrolledUpChat()
        defer { chat.window.isHidden = true }
        let surface = chat.surface
        let inside = told(of: surface) { ChatGraphUpdate.run { chat.controller.isEmpty = true } }
        #expect(inside == 0, "the controller's update told SwiftUI of a change inside its graph update")
        await chat.afterTheUpdate()
        #expect(!surface.showJump, "an empty chat has no jump button")
    }

    /// The follow flag is the transcript's own state as well as SwiftUI's: inside a graph update
    /// the transcript reads its new value at once, and SwiftUI hears of it after the update.
    @Test func theFollowFlagIsStoredAtOnceAndToldAfterTheUpdate() async throws {
        let surface = AgentChatSurface()
        surface.following = false
        let heard = Count()
        withObservationTracking {
            _ = surface.following
        } onChange: {
            heard.value += 1
        }
        ChatGraphUpdate.run {
            surface.following = true
            #expect(surface.following, "the same pass reads the value it wrote")
        }
        #expect(heard.value == 0, "SwiftUI was told inside its graph update")
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(heard.value == 1, "SwiftUI is told once the update has ended")
        #expect(surface.following)

        // Outside an update nothing waits, and a write that changes nothing tells nobody.
        let again = Count()
        withObservationTracking {
            _ = surface.following
        } onChange: {
            again.value += 1
        }
        surface.following = true
        #expect(again.value == 0, "a write that changes nothing told SwiftUI")
        surface.following = false
        #expect(again.value == 1, "outside a graph update SwiftUI is told at once")
    }
}
#endif
