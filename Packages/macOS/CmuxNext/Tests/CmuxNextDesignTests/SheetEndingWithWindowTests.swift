import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// A file chooser shown as a sheet on a window that closes under it (a `window.open` popup that closes, by its page
/// or its close button, while its page's chooser is up). AppKit never ends such a sheet: the chooser was never
/// answered, and the panel, handed out again by ``MadeAheadOpenPanel``, ran the old handler on its next Cancel, so
/// every later chooser of the app failed (other-Mac run on 6e420b7b). Here a real window closes under the sheet of
/// a stand-in panel, which a test host needs: it cannot make a real panel without its view service.
@MainActor @Suite(.closesItsWindows, .serialized) struct SheetEndingWithWindowTests {
    /// A panel whose sheet ends when its Cancel or the window's `endSheet` reaches it, or never (`stuck`).
    @MainActor private final class Panel: SheetEndingWithWindowPanel {
        let endsOnCancel: Bool
        let endsOnEndSheet: Bool
        private var answer: (@MainActor (NSApplication.ModalResponse) -> Void)?
        private(set) var shownOver: NSWindow?

        init(endsOnCancel: Bool, endsOnEndSheet: Bool = false) {
            self.endsOnCancel = endsOnCancel
            self.endsOnEndSheet = endsOnEndSheet
        }

        func showSheet(over window: NSWindow, answer: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
            shownOver = window
            self.answer = answer
        }

        func cancelShownSheet() { if endsOnCancel { end(.cancel) } }

        func endShownSheet(in window: NSWindow) { if endsOnEndSheet { end(.cancel) } }

        /// The person's own answer (OK or Cancel in the sheet).
        func end(_ response: NSApplication.ModalResponse) {
            let answer = answer
            self.answer = nil
            answer?(response)
        }
    }

    /// What the chooser's caller saw.
    @MainActor private final class Caller {
        var answers: [NSApplication.ModalResponse] = []
        var stuck = 0
    }

    private static func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 480, height: 320),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private static func begin(_ panel: Panel, on window: NSWindow) -> Caller {
        let caller = Caller()
        SheetEndingWithWindow.begin(panel, on: window, completionHandler: { caller.answers.append($0) },
                                    stuck: { caller.stuck += 1 })
        return caller
    }

    @Test func aWindowThatClosesUnderTheSheetAnswersTheChooserWithCancelOnce() {
        let window = Self.window()
        let panel = Panel(endsOnCancel: true)
        let caller = Self.begin(panel, on: window)
        #expect(panel.shownOver === window)
        #expect(caller.answers.isEmpty, "the chooser was answered before anyone chose")

        withExtendedLifetime(panel) { window.close() }

        #expect(caller.answers == [.cancel], "the chooser of a window that closed was not answered once with cancel")
        #expect(caller.stuck == 0, "a panel whose Cancel ended the sheet was reported stuck")
        panel.end(.OK)
        #expect(caller.answers == [.cancel], "the sheet's later answer reached the caller a second time")
    }

    @Test func aSheetOnlyTheWindowCanEndIsEndedByIt() {
        let window = Self.window()
        let panel = Panel(endsOnCancel: false, endsOnEndSheet: true)
        let caller = Self.begin(panel, on: window)

        // AppKit keeps a shown sheet alive; the stand-in is kept alive here (the helper holds it weakly).
        withExtendedLifetime(panel) { window.close() }

        #expect(caller.answers == [.cancel])
        #expect(caller.stuck == 0)
    }

    @Test func aSheetNothingEndsIsAnsweredAndReportedStuck() {
        let window = Self.window()
        let panel = Panel(endsOnCancel: false)
        let caller = Self.begin(panel, on: window)

        withExtendedLifetime(panel) { window.close() }

        // The caller (`MadeAheadOpenPanel`) then never hands the panel out again: its next chooser gets a new one.
        #expect(caller.answers == [.cancel], "a chooser whose sheet could not end was never answered")
        #expect(caller.stuck == 1, "a panel still caught in its sheet was not reported stuck")
    }

    @Test func anAnswerBeforeTheWindowClosesIsTheOnlyAnswer() {
        let window = Self.window()
        let panel = Panel(endsOnCancel: true)
        let caller = Self.begin(panel, on: window)

        panel.end(.OK)
        window.close()

        #expect(caller.answers == [.OK], "closing the window after the person chose answered the chooser again")
        #expect(caller.stuck == 0)
    }
}
