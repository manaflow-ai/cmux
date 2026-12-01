import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// A notice an agent, a script or a background event raised, with nothing for the person to do, never shows a
/// toast: it goes to the log and the center's `notices` (Leo, 2026-11-28: "i just dont think toasts all the time
/// popping up is really that useful/interesting/actionable. and it's also kinda ugly and non parseable"). What
/// still shows is one card per kind, never a stack.
@MainActor
@Suite(.closesItsWindows)
struct CmuxToastBackgroundTests {
    private static func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless],
                 backing: .buffered, defer: true)
    }

    /// A background notice (no action, Details only, or Don't Show Again) never shows; it is recorded, parseable.
    @Test func aBackgroundNoticeWithNoActionNeverShows() throws {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        let plain = center.show(CmuxToast(id: "session-registration.not-saved.lane-a", kind: "not-saved",
                                          message: "lane-a was not saved for restore", cause: .background), in: window)
        let details = center.show(CmuxToast(id: "cloud-change-resize", message: "Resize Machine by an agent or a script: lane-b",
                                            action: .details("Details"), cause: .background), in: window)
        #expect(plain.isDismissed)
        #expect(details.isDismissed)
        #expect(center.toasts(in: window).isEmpty)
        #expect(center.notices.map(\.shown) == [false, false])
        #expect(center.notices.map(\.cause) == [.background, .background])
        let line = try #require(center.notices.first?.jsonLine.data(using: .utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["event"] as? String == "toast")
        #expect(object["kind"] as? String == "not-saved")
        #expect(object["cause"] as? String == "background")
        #expect(object["shown"] as? Bool == false)
    }

    /// A toast that does not say who raised it asks the center: inside an agent's or a script's run the app answers
    /// background, and the notice stays off the screen; the person's own run shows it.
    @Test func anUntaggedToastFollowsTheRunThatRaisedIt() {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        var personsRun = false
        center.causeOfUntagged = { personsRun ? .person : .background }
        #expect(center.show(CmuxToast(id: "cloud-new-workspace-here", message: "Opened on lane-c"), in: window).isDismissed)
        personsRun = true
        #expect(!center.show(CmuxToast(id: "cloud-new-workspace-here", message: "Opened on lane-c"), in: window).isDismissed)
        #expect(center.toasts(in: window).map(\.id) == ["cloud-new-workspace-here"])
    }

    /// A background toast that offers the person something real to do (Undo, Retry, Open) still shows.
    @Test func aBackgroundToastWithARealActionShows() {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        let undo = center.show(CmuxToast(id: "auto-archive", message: "Archived 3 chats", action: .undo(), cause: .background), in: window)
        #expect(!undo.isDismissed)
        #expect(center.notices.last?.shown == true)
        undo.dismiss()
    }

    /// Notices of one kind are one card: the newest replaces the last, never a stack of three.
    @Test func noticesOfOneKindAreOneCard() {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        for name in ["lane-a", "lane-b", "lane-c"] {
            center.show(CmuxToast(id: "file-recovery:\(name)", kind: "file-recovery", message: "\(name) has no recovery copy"), in: window)
        }
        #expect(center.toasts(in: window).map(\.message) == ["lane-c has no recovery copy"])
        // An actionable toast of a kind keeps its own card: each draft's Open stays.
        center.show(CmuxToast(id: "recovery:1", kind: "recovery", message: "Draft 1", action: .reopen("Open")), in: window)
        center.show(CmuxToast(id: "recovery:2", kind: "recovery", message: "Draft 2", action: .reopen("Open")), in: window)
        #expect(center.toasts(in: window).map(\.id) == ["file-recovery:lane-c", "recovery:1", "recovery:2"])
    }

    /// A person's working toast whose result comes back as a background notice ends, not spinning forever.
    @Test func aBackgroundResultEndsTheWorkingToast() {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        let working = center.show(CmuxToast(id: "cloud-move", message: "Moving to Cloud…", duration: CmuxToast.untilClosed,
                                            tone: .working, working: true, cause: .person), in: window)
        center.show(CmuxToast(id: "cloud-move", message: "Moved", cause: .background), in: window)
        #expect(working.isDismissed)
        #expect(center.toasts(in: window).isEmpty)
    }

    /// The record keeps the newest ``CmuxToastCenter/noticeLimit``.
    @Test func theRecordIsBounded() {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        for index in 0..<(CmuxToastCenter.noticeLimit + 5) {
            center.show(CmuxToast(id: "n\(index)", message: "m", cause: .background), in: window)
        }
        #expect(center.notices.count == CmuxToastCenter.noticeLimit)
        #expect(center.notices.first?.id == "n5")
    }
}
