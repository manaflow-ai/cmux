// A hosted SwiftUI view and display frames: these run in the iOS simulator test pass.
#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A pushed workspace page draws its tabs screen from the display frame after the push's first
/// (`PageAfterPushFrame`): the frame that builds the destination and starts the transition does not
/// also build the page (the chat bench's warm opens were one frame of 140-220 ms each).
@MainActor @Suite(.serialized) struct PageAfterPushFrameTests {
    final class Marks {
        var built = 0
    }

    /// Waits up to `seconds` for `done`, letting the main run loop (and its display links) run.
    private func wait(_ seconds: Double = 2, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func runsOnceAndNotInTheFrameBeingBuilt() async {
        let marks = Marks()
        PushFirstFrame.afterThisFrame { marks.built += 1 }
        #expect(marks.built == 0, "it waits for the next display frame")
        await wait { marks.built > 0 }
        #expect(marks.built == 1)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(marks.built == 1, "one display frame, then the link is gone")
    }

    @Test func theContentIsBuiltAfterTheFirstFrame() async throws {
        let marks = Marks()
        let host = UIHostingController(rootView: PageAfterPushFrame {
            Color.red.onAppear { marks.built += 1 }
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        #expect(marks.built == 0, "the first frame draws the ground only")
        await wait { marks.built > 0 }
        #expect(marks.built == 1, "the content comes once, at the next display frame")
    }
}
#endif
