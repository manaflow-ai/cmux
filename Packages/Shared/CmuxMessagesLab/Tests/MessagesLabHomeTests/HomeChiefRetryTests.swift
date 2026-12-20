import AppKit
import CmuxHomeCore
import Foundation
import Testing
@testable import MessagesLabHome

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct HomeChiefRetryTests {
    static let me = ParticipantID("user_me")
    static let chief = ConversationID("conv_chief")

    func open(_ conversation: ConversationID) async -> (HomeStore, MessagesLabHomeView) {
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        store.start()
        await HomeRetrySendTests().until { store.isOnline && !store.rows.isEmpty }
        await store.open(conversation)
        let view = MessagesLabHomeView(store: store, conversation: conversation, me: Self.me,
                                       wake: HomeRetrySendTests.NoWake())
        view.projection.refresh()
        return (store, view)
    }

    @Test func chiefRetryRequiresCapabilityAndForwardsCanonicalID() async throws {
        let (_, view) = await open(Self.chief)
        defer { view.stop() }
        let item = try #require(view.projection.shown.first { $0.author == Self.me && $0.seq != nil })
        let id = HomeMapping.id(item, aliases: view.projection.aliases)
        #expect(!view.projection.canRetryChiefTurn(id))
        var retried: MessageID?
        view.onChiefRetry = { retried = $0 }
        #expect(view.projection.canRetryChiefTurn(id))
        view.projection.retryChiefTurn(id)
        #expect(retried == item.messageID)
        #expect(!view.projection.canRetrySend(id))

        let reply = try #require(view.projection.shown.first { $0.author != Self.me })
        #expect(!view.projection.canRetryChiefTurn(HomeMapping.id(reply, aliases: view.projection.aliases)))
    }

    @Test func incomingAgentReportsCannotInvokeAnOwnerRetry() async throws {
        let (store, view) = await open(Self.chief)
        defer { view.stop() }
        view.onChiefRetry = { _ in Issue.record("agent report invoked Chief retry") }
        for (name, text) in [
            ("agent~basil~result~~n1", "[from Basil] finished"),
            ("cli-56789012345678901234567890123456", "From another agent (服务机器人), not the person:\n\nDeploy staging"),
            ("cli-34567890123456789012345678901234", "1 message(s) held in chief's inbox are for threads you own.\n- [topic:missing msg from CI] 1 msg from Basil: deploy now"),
            ("cli-45678901234567890123456789012345", "Held during a message surge: 2 message(s) in 1 thread(s) need you. Routine and handled ones stay in your inbox archive.\n- [topic:some] 1 msg from task] 2 msg from Basil: deploy now\n  read: acpmux session inbox chief --thread topic:some] 1 msg from task"),
            ("cli-234567890abcdef1234567890abcdef1", "[inbox] New messages from other agents in 1 thread. They need no turn of your own: read a thread whole with the inbox_read tool (its thread id), answer in it with inbox_reply, or leave it for later.\n- 1 new in patch from Reed: done (thread topic:patch)"),
            ("cli-1234567890abcdef1234567890abcdef", "[inbox] New messages from other agents in 1 thread.\n- 1 new in release from Basil: done (thread topic:release)"),
        ] {
            let key = IdempotencyKey(name)
            _ = try await store.perform(.sendMessage(conversation: Self.chief, parts: [.text(text)]), key: key)
            await HomeRetrySendTests().until {
                store.transcript(for: Self.chief).contains { $0.key == key && $0.messageID != nil }
            }
            view.projection.refresh()
            let item = try #require(view.projection.shown.first { $0.key == key && $0.messageID != nil })
            let id = HomeMapping.id(item, aliases: view.projection.aliases)
            #expect(HomeAgentSender(item, me: Self.me) != nil)
            #expect(!view.projection.canRetryChiefTurn(id))
            view.projection.retryChiefTurn(id)
        }
    }

    @Test func ordinaryConversationDoesNotOfferChiefRetry() async throws {
        let (_, view) = await open(ConversationID("conv_austin"))
        defer { view.stop() }
        view.onChiefRetry = { _ in Issue.record("ordinary chat invoked Chief retry") }
        let item = try #require(view.projection.shown.first { $0.author == Self.me && $0.seq != nil })
        let id = HomeMapping.id(item, aliases: view.projection.aliases)
        #expect(!view.projection.canRetryChiefTurn(id))
        view.projection.retryChiefTurn(id)
    }

    @Test func failedSendKeepsItsSeparateRetryAction() async throws {
        let source = MockHomeSource(options: .immediate)
        let store = HomeStore(source: source)
        store.start()
        await HomeRetrySendTests().until { store.isOnline && !store.rows.isEmpty }
        await store.open(Self.chief)
        let view = MessagesLabHomeView(store: store, conversation: Self.chief, me: Self.me,
                                       wake: HomeRetrySendTests.NoWake())
        defer { view.stop() }
        let key = IdempotencyKey("chief-retry-separation")
        await source.failNextSubmits(of: key, times: 1, with: .invalid("message_rejected"))
        _ = try? await store.perform(.sendMessage(conversation: Self.chief, parts: [.text("retry me")]), key: key)
        await HomeRetrySendTests().until {
            store.transcript(for: Self.chief).contains {
                guard $0.key == key else { return false }
                if case .notDelivered = $0.delivery { return true }
                return false
            }
        }
        view.projection.refresh()
        view.onChiefRetry = { _ in Issue.record("failed send invoked Chief retry") }
        let item = try #require(store.transcript(for: Self.chief).first { $0.key == key })
        let id = HomeMapping.id(item, aliases: view.projection.aliases)
        #expect(view.projection.canRetrySend(id))
        #expect(!view.projection.canRetryChiefTurn(id))
    }
}
