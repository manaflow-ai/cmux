import AppKit
@testable import CmuxNextDesign
import Testing

/// SECURITY: the card a command in a terminal can bring up: only the person's own click, or the other proof, is a yes.
@MainActor @Suite(.serialized) struct CmuxPersonConfirmationTests {
    init() { _ = NSApplication.shared }

    static let spec = CmuxPersonConfirmation.spec(title: "Change it?", body: "to on", confirm: "Change", cancel: "Cancel", otherWay: "Use Touch ID or Password…")

    func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Asks on a card and hands it to `act` once it shows; the answer.
    func ask(_ card: CmuxPersonConfirmation, waits: @escaping @MainActor () -> String? = { nil }, otherWay: @escaping @MainActor () async -> Bool = { false },
             _ act: @MainActor (CmuxDialogView, Task<Bool, Never>) async throws -> Void) async throws -> Bool {
        let window = window()
        let answer = Task { await card.ask(Self.spec, over: window, waits: waits, otherWay: otherWay) }
        while card.panel.dialogView == nil { await Task.yield() }
        try await act(#require(card.panel.dialogView), answer)
        let yes = await answer.value
        #expect(card.panel.dialogView == nil, "the card stays after its answer")
        return yes
    }

    @Test func aPressThatIsNotThePersonsClickIsNoYes() async throws {
        let card = CmuxPersonConfirmation(isPersonEvent: { _ in false })
        let yes = try await ask(card) { view, answer in
            #expect(view.spec.defaultButton == nil, "Return confirms")
            let confirm = try #require(view.buttonView(CmuxPersonConfirmation.confirmID))
            #expect(!confirm.accessibilityPerformPress())
            confirm.performClick(nil)
            for _ in 0..<5 { await Task.yield() }
            #expect(card.panel.dialogView != nil, "a press answered the card")
            answer.cancel()
        }
        #expect(!yes)
    }

    @Test func theOtherProofIsAYesAndItsRefusalLeavesTheCard() async throws {
        let card = CmuxPersonConfirmation(isPersonEvent: { _ in false })
        var asked = 0
        let yes = try await ask(card, otherWay: { asked += 1; return asked == 2 }) { view, _ in
            let other = try #require(view.buttonView(CmuxPersonConfirmation.otherWayID))
            other.performClick(nil)
            while asked < 1 { await Task.yield() }
            for _ in 0..<5 { await Task.yield() }
            #expect(card.panel.dialogView != nil, "a cancelled Touch ID ended the question")
            other.performClick(nil)
        }
        #expect(yes)
        #expect(asked == 2)
    }

    /// After a cancelled question the card says why it does not ask again, once: further presses draw no new card, so
    /// they never hold off the person's own click.
    @Test func aPressDuringTheWaitSaysWhyOnceAndAsksNothing() async throws {
        let card = CmuxPersonConfirmation(isPersonEvent: { _ in false })
        var asked = 0
        var why: String? = "Try again in a moment."
        let yes = try await ask(card, waits: { why }, otherWay: { asked += 1; return true }) { first, _ in
            try #require(first.buttonView(CmuxPersonConfirmation.otherWayID)).performClick(nil)
            let told = try #require(card.panel.dialogView)
            #expect(told.spec.error == why && told.spec.title == Self.spec.title)
            for _ in 0..<3 { told.buttonView(CmuxPersonConfirmation.otherWayID)?.performClick(nil) }
            for _ in 0..<5 { await Task.yield() }
            #expect(card.panel.dialogView === told, "a press drew the card again")
            // The time left goes down in the same card.
            why = "Try again now."
            told.buttonView(CmuxPersonConfirmation.otherWayID)?.performClick(nil)
            #expect(card.panel.dialogView === told, "a new text drew the card again")
            #expect(told.errorLabel?.stringValue == why && told.spec.error == why)
            #expect(asked == 0)
            why = nil
            told.buttonView(CmuxPersonConfirmation.otherWayID)?.performClick(nil)
        }
        #expect(yes)
        #expect(asked == 1)
    }

    @Test func aSecondQuestionWhileOneShowsIsANo() async throws {
        let card = CmuxPersonConfirmation(isPersonEvent: { _ in true })
        let window = window()
        let yes = try await ask(card) { view, _ in
            #expect(await !card.ask(Self.spec, over: window, otherWay: { true }))
            #expect(card.panel.dialogView === view)
            view.buttonView(CmuxPersonConfirmation.cancelID)?.performClick(nil)
        }
        #expect(!yes)
        // The next question has a card again.
        let again = try await ask(card, otherWay: { true }) { view, _ in
            view.buttonView(CmuxPersonConfirmation.otherWayID)?.performClick(nil)
        }
        #expect(again)
    }
}
