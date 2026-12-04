#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// I24: New Tab > New Chat opens a chat here at once, keyboard up, and the Mac's chat takes it
/// over a few seconds later. At that moment the transcript's keyboard layout guide fell back to
/// its unplaced frame, (0, 874, 0, 0) on an iPhone 17 Pro, while the keyboard stayed at 546. The
/// stack then rested as if the keyboard were down, and "What should Claude do?", centred above
/// it, dropped 147 pt behind the composer. Now a guide that is not placed hands the stack to
/// the keyboard's notified frame, which the chat already holds.
@MainActor
@Suite(.serialized) struct ChatKeyboardSourceTests {
    static let bounds = CGRect(x: 0, y: 0, width: 402, height: 874)
    /// The keyboard as the guide follows it, and as the guide reads when it is not placed.
    static let keyboardUp = CGRect(x: 0, y: 546, width: 402, height: 328)
    static let unplaced = CGRect(x: 0, y: 874, width: 0, height: 0)

    @Test func theGuideIsFollowedOnlyWhileItIsPlaced() {
        let b = Self.bounds
        #expect(ChatKeyboardSource.current(guideStalls: false, guide: Self.keyboardUp, bounds: b) == .layoutGuide)
        #expect(ChatKeyboardSource.current(guideStalls: false, guide: CGRect(x: 0, y: 874, width: 402, height: 0), bounds: b)
                == .layoutGuide, "the guide at rest, keyboard down")
        #expect(ChatKeyboardSource.current(guideStalls: false, guide: Self.unplaced, bounds: b) == .notified,
                "the guide's unplaced frame while the keyboard stays up (I24)")
        #expect(ChatKeyboardSource.current(guideStalls: false, guide: CGRect(x: 0, y: 120, width: 0, height: 44), bounds: b)
                == .notified, "a hardware keyboard's 0-wide frame near the top")
        #expect(ChatKeyboardSource.current(guideStalls: true, guide: Self.keyboardUp, bounds: b) == .notified,
                "a guide seen to stall is never followed")
    }

    @Test func onlyAPlacedGuideLeftBehindByTheKeyboardStalls() {
        let b = Self.bounds
        #expect(ChatKeyboardSource.guideStalls(guide: CGRect(x: 0, y: 874, width: 402, height: 0), keyboardTop: 546, bounds: b),
                "the iOS 27.0 simulator: the guide stayed at the bottom edge under a docked keyboard")
        #expect(!ChatKeyboardSource.guideStalls(guide: Self.unplaced, keyboardTop: 546, bounds: b),
                "an unplaced guide is followed by the notified frame already: not every chat's")
        #expect(!ChatKeyboardSource.guideStalls(guide: Self.keyboardUp, keyboardTop: 546, bounds: b))
        #expect(!ChatKeyboardSource.guideStalls(guide: CGRect(x: 0, y: 874, width: 402, height: 0), keyboardTop: 874, bounds: b),
                "the keyboard going down")
    }

    /// The bind as the trace saw it: the keyboard up and notified, then the guide unplaced.
    @Test func thePromptStaysCentredAboveTheStackWhenTheGuideGoesAway() throws {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        let surface = AgentChatSurface()
        surface.restingStack = ChatRestingStack(height: 96, bottomGap: 42)
        surface.composerFocused = true
        let controller = ChatTranscriptController(
            placement: .external, surface: surface, store: store,
            empty: AnyView(Text("What should Claude do?").frame(height: 100)), dock: nil, jump: nil
        )
        var guide = Self.keyboardUp
        controller.keyboardGuideFrame = { _ in guide }
        controller.topInset = 120
        controller.isEmpty = true
        let window = UIWindow(frame: Self.bounds)
        defer { window.isHidden = true }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()

        func keyboard(_ end: CGRect) {
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                                            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: end)])
            controller.view.layoutIfNeeded()
        }
        func settle() {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }

        keyboard(Self.keyboardUp)
        // The Mac's chat takes the tab over: the guide reads its unplaced frame, the keyboard stays.
        guide = Self.unplaced
        settle()
        #expect(controller.followsNotifiedKeyboard)
        let stackTop = Self.keyboardUp.minY - ChatTranscriptController.dockGap - 96
        let open = controller.openArea.layoutFrame
        #expect(abs(open.maxY - stackTop) < 0.5, "the open area ends at the stack's top over the keyboard, not at rest (\(open))")
        #expect(abs(controller.emptyHost.view.center.y - open.midY) < 0.5, "the prompt is centred in it")

        // The keyboard goes down: the stack follows it to its resting place.
        keyboard(CGRect(x: 0, y: 874, width: 402, height: 328))
        let rested = controller.openArea.layoutFrame
        #expect(abs(rested.maxY - (Self.bounds.height - 42 - 96)) < 0.5, "at rest with the keyboard down (\(rested))")
    }
}
#endif
