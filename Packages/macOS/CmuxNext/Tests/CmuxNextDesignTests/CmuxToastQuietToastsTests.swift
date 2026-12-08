import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Quiet Toasts (`experiments.quietToasts`, ``CmuxToastCenter/quietToasts``, off by default): a person's toast shows only
/// when it has something to do or say back; a plain confirmation goes to the log and `notices` with `why: quiet`
/// (Leo, 2026-11-28: "i just dont think toasts all the time popping up is really that useful/interesting/actionable.
/// and it's also kinda ugly and non parseable").
@MainActor
@Suite(.closesItsWindows)
struct CmuxToastQuietToastsTests {
    private static func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless],
                 backing: .buffered, defer: true)
    }

    /// Off (the default), a person's confirmation shows as it does today.
    @Test func offAPersonsConfirmationShows() {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        #expect(!center.quietToasts)
        #expect(!center.show(CmuxToast(id: "copied", message: "Copied", cause: .person), in: window).isDismissed)
        #expect(center.toasts(in: window).map(\.id) == ["copied"])
    }

    /// On, a person's plain confirmation (neutral or success, Details only) goes to the log with why it did not show.
    @Test func onAPersonsConfirmationGoesToTheLog() throws {
        let center = CmuxToastCenter()
        center.quietToasts = true
        let window = Self.window()
        defer { window.closeAfterTest() }
        let copied = center.show(CmuxToast(id: "copied", message: "Copied", cause: .person), in: window)
        let saved = center.show(CmuxToast(id: "saved", message: "Saved", action: .details("Details"), tone: .success,
                                          cause: .person), in: window)
        #expect(copied.isDismissed)
        #expect(saved.isDismissed)
        #expect(center.toasts(in: window).isEmpty)
        #expect(center.notices.map(\.why) == ["quiet", "quiet"])
        let line = try #require(center.notices.first?.jsonLine.data(using: .utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["why"] as? String == "quiet")
        #expect(object["shown"] as? Bool == false)
    }

    /// On, what the person can act on or is waiting for still shows: an Undo, an error, a run's progress and the
    /// result that turns its card, a prompt, a zoom echo.
    @Test func onWhatThePersonCanActOnStillShows() {
        let center = CmuxToastCenter()
        center.quietToasts = true
        let window = Self.window()
        defer { window.closeAfterTest() }
        #expect(!center.show(CmuxToast(id: "closed-tab", message: "Closed tab", action: .undo(), cause: .person), in: window).isDismissed)
        #expect(!center.show(CmuxToast(id: CmuxToast.refusalID, message: "No room to split", cause: .person), in: window).isDismissed)
        #expect(!center.show(CmuxToast(id: "zoom", message: "120%", duration: .seconds(1), keepsDuration: true, cause: .person),
                             in: window).isDismissed)
        #expect(center.toasts(in: window).map(\.id) == ["closed-tab", CmuxToast.refusalID, "zoom"])
        let other = Self.window()
        defer { other.closeAfterTest() }
        #expect(!center.show(CmuxToast(id: "move", message: "Moving to Cloud", tone: .working, working: true, cause: .person),
                             in: other).isDismissed)
        #expect(!center.show(CmuxToast(id: "move", message: "Moved to Cloud", tone: .success, cause: .person), in: other).isDismissed)
        #expect(center.toasts(in: other).map(\.message) == ["Moved to Cloud"])
        #expect(center.notices.allSatisfy { $0.shown && $0.why == nil })
    }

    /// A background notice still says why it did not show.
    @Test func aBackgroundNoticeSaysBackground() {
        let center = CmuxToastCenter()
        let window = Self.window()
        defer { window.closeAfterTest() }
        center.show(CmuxToast(id: "lane", message: "lane-a was not saved", cause: .background), in: window)
        #expect(center.notices.map(\.why) == ["background"])
    }
}
