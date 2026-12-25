#if os(iOS) && DEBUG
@testable import CmuxConversationCore
@testable import CmuxConversationUI
import CmuxMobileSupport
import Foundation
import Testing
import UIKit

/// Aziz, 2026-12-18: menus make him "chase" their options. The conversation's translation
/// indicator ("Translating from Spanish", its menu Stop Translation or Download) set its button's
/// `menu` again on every change of the conversation's store: a Chief at work changes it with each
/// typing tick and each message, so an open menu was rebuilt under the finger. Its menu is now
/// built when it opens, from what the indicator says then.
@MainActor
@Suite(.serialized)
struct ChiefTranslationMenuStillTests {
    private func settle(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func message(_ seq: Int, from sender: String, _ text: String) -> ConversationMessage {
        ConversationMessage(id: "m\(seq)", seq: seq, clientMessageID: "c\(seq)", senderID: sender,
                            sentAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(seq)), text: text)
    }

    /// A conversation translating automatically from Spanish, on screen.
    private func translating() async throws -> (ConversationViewController, UIWindow) {
        let store = ConversationStore(backend: QuietBackend())
        let controller = ConversationViewController(store: store, options: .init())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        store.translations.translator = EchoTranslator()
        let spanish = message(1, from: "chief", "¡Hola! ¿Cómo va todo por allá?")
        store.apply(.message(spanish, eventSeq: 1))
        settle()
        #expect(store.translations.translateConversation(from: spanish, source: Locale.Language(identifier: "es")) == .started)
        try await waitUntil("the indicator shows") { store.translations.indicator != nil }
        settle(0.2)
        return (controller, window)
    }

    @Test func aChiefAtWorkDoesNotRebuildTheIndicatorsMenu() async throws {
        let (controller, window) = try await translating()
        defer { window.isHidden = true; controller.store.stop() }
        let indicator = try #require(controller.view.subviews.lazy.compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == "conversation.translation.indicator" })
        #expect(!indicator.isHidden, "the indicator never showed")
        let built = MenuBuildProbe.count("chief.translation")
        let menu = indicator.menu

        // Chief at work: typing on and off, and its messages (translated as they come), twenty
        // changes of the conversation that leave the indicator as it was.
        for n in 1 ... 10 {
            controller.store.apply(.typing(participantID: "chief", isTyping: n % 2 == 1))
            settle()
            controller.store.apply(.message(message(10 + n, from: "chief", "Sigo trabajando, paso \(n)."), eventSeq: 10 + n))
            settle()
        }
        settle(0.2)
        #expect(controller.store.translations.indicator != nil, "translation stopped on its own")
        #expect(MenuBuildProbe.count("chief.translation") == built,
                "the indicator's menu was built \(MenuBuildProbe.count("chief.translation") - built) more times over 20 changes of the conversation")
        #expect(indicator.menu === menu, "the indicator's menu was replaced while the conversation changed")
    }

    /// What the menu shows still follows the indicator: its rows are read when it opens.
    @Test func theMenuReadsTheIndicatorWhenItOpens() async throws {
        let (controller, window) = try await translating()
        defer { window.isHidden = true; controller.store.stop() }
        let built = MenuBuildProbe.count("chief.translation")
        let titles = controller.translationIndicatorActions().compactMap { ($0 as? UIAction)?.title }
        #expect(titles == ["Stop Translation"], "the menu lists \(titles)")
        #expect(MenuBuildProbe.count("chief.translation") == built + 1)
        controller.store.translations.stopTranslating()
        #expect(controller.translationIndicatorActions().isEmpty, "a stopped translation still lists rows")
    }
}

/// Translates every text to itself with a mark, on a phone with every language installed.
@MainActor
private final class EchoTranslator: ConversationTranslating {
    func availability(from source: Locale.Language, to target: Locale.Language) async -> ConversationTranslationAvailability { .installed }
    func supportedLanguages() async -> [Locale.Language] { ["en", "es"].map(Locale.Language.init(identifier:)) }
    func translate(_ texts: [String: String], from source: Locale.Language, to target: Locale.Language) async throws -> [String: String] {
        texts.mapValues { "[en] \($0)" }
    }
}

private final class QuietBackend: ConversationBackend, Sendable {
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { _ in } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage { .init(messages: [], hasMore: false) }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in menu tests") }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { throw unsupported }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw unsupported }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw unsupported }
    func unsend(messageID: String) async throws -> ConversationMessage { throw unsupported }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw unsupported }
    func close() {}
}
#endif
