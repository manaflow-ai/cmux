#if os(iOS) && DEBUG
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// TestFlight 1.2.0 (20261210194441) aborted on Aziz's iPhone 17 Pro Max (2026-12-10 13:08:34 PST,
/// SIGABRT, `AG::precondition_failure` in `AG::Graph::value_set`) on a tap on Send, 64 ms after the
/// last key of a draft, with the reader scrolled up:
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
/// The rule the fix keeps (`DrawnHeightReport`): a height report writes nothing SwiftUI observes;
/// such a write waits for the update to end and is worked out again then.
@MainActor
@Suite(.serialized) struct DrawnHeightReportWriteTests {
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
    }

    /// Writes to the surface's observed jump and follow state, counted while `body` runs.
    final class Writes: @unchecked Sendable {
        var count = 0
    }

    /// A pushed chat, taller than the screen, with the reader on its first turn: the jump button
    /// shows and the chat does not follow.
    static func scrolledUpChat(reducesMotion: Bool = true) throws -> Chat {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0 ..< 30).flatMap { SmoothChatTests.turn($0) }))
        let surface = AgentChatSurface()
        let controller = ChatTranscriptController(
            placement: .owned, surface: surface, store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)),
            jump: AnyView(AgentChatJumpButton(surface: surface))
        )
        if reducesMotion { controller.reducesMotion = { true } }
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

    /// Counts observed writes of the jump and follow state while `body` runs.
    static func observedWrites(to surface: AgentChatSurface, during body: () -> Void) -> Int {
        let writes = Writes()
        withObservationTracking {
            _ = (surface.showJump, surface.following)
        } onChange: {
            writes.count += 1
        }
        body()
        return writes.count
    }

    /// The crash itself, with Observation standing in for SwiftUI: the update SwiftUI runs inside
    /// the first write (step 2) sets the reporter's `animatableData` (step 3). Nothing observed
    /// may be written from there (step 4).
    @Test func aReportInsideTheJumpButtonsOwnWriteWritesNothingObserved() async throws {
        let chat = try Self.scrolledUpChat()
        defer { chat.window.isHidden = true }
        let surface = chat.surface
        let inside = Writes()
        let reports = Writes()
        withObservationTracking {
            _ = surface.showJump
        } onChange: {
            // Observation's `willSet`: `showJump` still reads `true` here, as it did for the
            // transcript in the crash.
            MainActor.assumeIsolated {
                reports.count += 1
                inside.count = Self.observedWrites(to: surface) { chat.report(180) }
            }
        }
        // Send, with the reader scrolled up (`ChatPromptSentAction` calls this).
        surface.sentPrompt()
        try #require(reports.count == 1, "bringing the reader down hides the jump button, which SwiftUI observes")
        #expect(inside.count == 0,
                "a height report inside the jump button's own write wrote observed state again, inside SwiftUI's graph update (the abort)")
        #expect(!surface.showJump, "the reader is on the newest turn: no jump button")
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        chat.frames(2)
        #expect(!surface.showJump, "the write that waited for the update changes nothing: the button stays hidden")
        #expect(surface.following, "the chat follows its newest turn")
    }

    /// A report that changes the jump button by itself (no write around it): the button's state
    /// is written after the update, not in it, and is right by the next frame.
    @Test func aReportThatHidesTheJumpButtonWritesItAfterTheUpdate() async throws {
        let chat = try Self.scrolledUpChat()
        defer { chat.window.isHidden = true }
        let surface = chat.surface
        // The chat follows again (a chase to the newest turn), and the button has not heard yet.
        surface.following = true
        try #require(surface.showJump)
        let inside = Self.observedWrites(to: surface) { chat.report(180) }
        #expect(inside == 0, "the report wrote observed state inside SwiftUI's graph update")
        #expect(surface.showJump, "the write waits for the update to end")
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(!surface.showJump, "after the update the jump button is hidden: the chat follows its newest turn")
    }
}

/// The same crash with SwiftUI itself: a stack whose height is on a spring, drawn by a hosting
/// view that reads the jump button's state as the real bottom stack does, and a Send with the
/// reader scrolled up. Before the fix this aborts the test process (`AG::precondition_failure`),
/// so it has a suite of its own.
@MainActor
@Suite(.serialized) struct DrawnHeightReportAbortTests {
    @MainActor @Observable final class Stack {
        var height: CGFloat = 120
        @ObservationIgnored var frames: [CGFloat] = []
    }

    struct AnimatedStack: View {
        let surface: AgentChatSurface
        let stack: Stack

        var body: some View {
            Color.clear
                .frame(width: 120, height: 24)
                .opacity(surface.showJump ? 1 : 0.9)
                .modifier(DrawnHeightReporter(height: stack.height) { height in
                    stack.frames.append(height)
                    surface.drawnStackHeight = height
                    surface.stackHeightFrame?(height)
                })
        }
    }

    @Test func sendWhileTheStackIsOnItsSpringDoesNotAbort() async throws {
        let chat = try DrawnHeightReportWriteTests.scrolledUpChat(reducesMotion: false)
        defer { chat.window.isHidden = true }
        let surface = chat.surface
        let stack = Stack()
        let host = UIHostingController(rootView: AnimatedStack(surface: surface, stack: stack))
        chat.controller.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: 120, height: 24)
        chat.controller.view.addSubview(host.view)
        host.didMove(toParent: chat.controller)
        chat.frames(4)
        try #require(surface.showJump, "still scrolled up with the stack drawn")

        // A new line in the draft: the stack grows on a spring, a frame at a time.
        withAnimation(.linear(duration: 2)) { stack.height = 320 }
        for _ in 0 ..< 50 where !stack.frames.contains(where: { $0 > 121 && $0 < 319 }) { chat.frames(1) }
        try #require(stack.frames.contains { $0 > 121 && $0 < 319 },
                     "the stack's height is drawn frame by frame while it animates (frames: \(stack.frames.suffix(6)))")
        try #require(surface.showJump, "the reader is still scrolled up as the stack grows")

        // Send. On the broken build the app aborts inside this call.
        surface.sentPrompt()
        chat.frames(10)
        #expect(!surface.showJump, "the reader was brought to the newest turn: no jump button")
        #expect(surface.following, "the chat follows its newest turn")
    }
}
#endif
