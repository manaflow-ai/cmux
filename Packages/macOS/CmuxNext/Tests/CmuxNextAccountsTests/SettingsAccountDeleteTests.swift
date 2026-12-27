import AppKit
@testable import CmuxNextAccounts
import CmuxNextPages
import CmuxNextPageContract
import Foundation
import Testing

/// Settings > Accounts > Delete Account can never run on one click: the app refuses a call without the typed
/// word or without the person's approval on this Mac's dialog, and asks the dialog only for the typed call.
@MainActor struct SettingsAccountDeleteTests {
    final class Ledger { var deleted = 0; var signedOut = 0 }

    final class Presenter: PageConfirmationPresenter {
        var answer: Bool
        var asked: [PageConfirmation] = []
        init(_ answer: Bool) { self.answer = answer }
        func confirm(_ confirmation: PageConfirmation, anchor: NSView?) async -> Bool {
            asked.append(confirmation)
            return answer
        }
    }

    func provider(_ ledger: Ledger, fails: Bool = false) -> SettingsAccountDelete {
        SettingsAccountDelete(delete: {
            if fails { throw URLError(.timedOut) }
            ledger.deleted += 1
        }, signOut: { ledger.signedOut += 1 })
    }

    func confirming(_ inner: SettingsAccountDelete, _ presenter: Presenter) -> ConfirmingPageProvider {
        ConfirmingPageProvider(inner: inner, presenter: presenter) { op, params in
            SettingsAccountDelete.dialog(op: op, params: params, account: "person@example.com")
        }
    }

    static let typed: JSONValue = ["confirmation": .string(SettingsAccountDelete.phrase)]
    static let page = PageCallContext(page: "cmux.settings", userGesture: true, gestureEvent: 1)

    @Test func approvedAndTypedDeletesThenSignsOut() async throws {
        let ledger = Ledger(), presenter = Presenter(true)
        let answer = try await confirming(provider(ledger), presenter).call(SettingsAccountDelete.op, params: Self.typed, context: Self.page)
        #expect(answer["deleted"]?.boolValue == true)
        #expect(ledger.deleted == 1 && ledger.signedOut == 1)
        #expect(presenter.asked.count == 1)
        #expect(presenter.asked.first?.kind == .delete && presenter.asked.first?.name == "person@example.com")
        #expect(presenter.asked.first?.isDestructive == true)
    }

    @Test func declinedOnTheDialogDeletesNothing() async {
        let ledger = Ledger()
        await #expect(throws: PageError.self) {
            try await confirming(provider(ledger), Presenter(false)).call(SettingsAccountDelete.op, params: Self.typed, context: Self.page)
        }
        #expect(ledger.deleted == 0 && ledger.signedOut == 0)
    }

    @Test func withoutTheTypedWordNoDialogAndNothingDeleted() async {
        let ledger = Ledger(), presenter = Presenter(true)
        for params: JSONValue in [[:], ["confirmation": .string("delete")], ["confirmation": .string("DELETE ")]] {
            await #expect(throws: PageError.self) {
                try await confirming(provider(ledger), presenter).call(SettingsAccountDelete.op, params: params, context: Self.page)
            }
        }
        #expect(presenter.asked.isEmpty)
        #expect(ledger.deleted == 0)
    }

    /// A call that did not pass the dialog (a page click, even with the word and a real gesture) is refused.
    @Test func aPageGestureAloneIsNotTheDialogsApproval() async {
        let ledger = Ledger()
        await #expect(throws: PageError.self) {
            try await provider(ledger).call(SettingsAccountDelete.op, params: Self.typed, context: Self.page)
        }
        #expect(ledger.deleted == 0)
    }

    @Test func aFailedDeletionKeepsTheSignIn() async {
        let ledger = Ledger()
        await #expect(throws: PageError.self) {
            try await confirming(provider(ledger, fails: true), Presenter(true)).call(SettingsAccountDelete.op, params: Self.typed, context: Self.page)
        }
        #expect(ledger.signedOut == 0)
    }
}
