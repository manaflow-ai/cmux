import CmuxConversationCore
import CmuxMobileDesign
import Foundation
import Testing
@testable import CmuxMobileChief

/// The App Review demo account's Chief (App Review, 2026-12-03): with Cloud hidden and no Mac, the demo account's
/// Chief sat offline and sent nothing. Its simulated Mac's Chief is connected, says it is a demonstration, and
/// answers a sent message in the phone; it is compiled into every build (no DEBUG guard).
@MainActor @Suite struct ReviewDemoChiefTests {
    @Test func connectsSaysItIsADemoAndAnswers() async throws {
        let identity = ChiefIdentity.standard
        let backend = ReviewDemoChiefBackend(identity: identity, sleep: { _ in })
        var events = backend.events().makeAsyncIterator()
        guard case .connected = await events.next() else {
            Issue.record("the demo Chief must connect, not report itself offline")
            return
        }
        let first = try await backend.history(beforeSeq: nil, limit: 50).messages
        #expect(first.count == 1)
        #expect(first.first?.senderID == identity.chiefID)
        #expect(first.first?.text.contains("demonstration") == true)
        #expect(first.first?.text.contains("nothing you send leaves this \(CmuxMobileDevice.name)") == true)

        let sent = try await backend.send(ConversationOutgoingDraft(clientMessageID: "c-1", text: "How do I use the terminal?",
                                                                    replyToID: nil, attachmentIDs: []))
        #expect(sent.senderID == identity.meID)
        var reply: ConversationMessage?
        while reply == nil, let event = await events.next() {
            if case let .message(message, _) = event, message.senderID == identity.chiefID { reply = message }
        }
        #expect(reply?.text == ReviewDemoChiefBackend.Script.reply(to: "How do I use the terminal?"))
        #expect(reply?.text.contains("terminal") == true)
        let again = try await backend.send(ConversationOutgoingDraft(clientMessageID: "c-1", text: "How do I use the terminal?",
                                                                     replyToID: nil, attachmentIDs: []))
        #expect(again.id == sent.id, "a resend of the same client id is the same message")
    }

    @Test func everyWordGetsAnAnswer() {
        #expect(ReviewDemoChiefBackend.Script.reply(to: "open the browser").contains("Tabs"))
        #expect(ReviewDemoChiefBackend.Script.reply(to: "delete my account").contains("Delete Account"))
        #expect(ReviewDemoChiefBackend.Script.reply(to: "xyzzy") == ReviewDemoChiefBackend.Script.fallback)
    }

    @Test func demoAccountUsesItAndSignOutTakesItAway() {
        let sources = ChiefSources(mac: ChiefSession(backend: ChiefOfflineBackend()), cloud: ChiefSession(backend: ChiefOfflineBackend()),
                                   selection: UserDefaults(suiteName: "review-demo-chief-\(UUID())")!)
        sources.useReviewDemo(macName: "MacBook Pro")
        #expect(sources.mac.backend is ReviewDemoChiefBackend)
        #expect(sources.mac.macName == "MacBook Pro")
        sources.stop()
        #expect(!(sources.mac.backend is ReviewDemoChiefBackend))
    }
}
