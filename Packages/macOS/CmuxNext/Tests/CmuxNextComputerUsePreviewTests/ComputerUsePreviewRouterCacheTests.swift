@testable import CmuxNextComputerUsePreview
import CmuxNextPageContract
import Testing

@MainActor
struct ComputerUsePreviewRouterCacheTests {
    private static func payload(session: String, chat: String) -> JSONValue {
        .object([
            "session": .string(session),
            "surface": .object(["chat": .string(chat)]),
            "card": .object([
                "session": .string(session),
                "app": .string("Notes"),
                "done": .bool(false),
                "frame": .string("data:image/jpeg;base64,AA=="),
            ]),
        ])
    }

    @Test func chatCardsUseFifoEvictionInsteadOfWipingAllActiveChats() {
        var replayed: [String] = []
        let router = ComputerUsePreviewRouter(
            showChat: { chat, card, _ in
                if card != nil { replayed.append(chat) }
                return false
            },
            terminal: { _ in nil }
        )

        for i in 0..<40 {
            router.take(Self.payload(session: "s-\(i)", chat: "c-\(i)"))
        }
        #expect(router.chatCardCount == 32)

        replayed.removeAll()
        router.replayChats()
        let replayedSet = Set(replayed)
        #expect(replayedSet.count == 32)
        #expect(!replayedSet.contains("c-0"))
        #expect(!replayedSet.contains("c-7"))
        #expect(replayedSet.contains("c-8"))
        #expect(replayedSet.contains("c-39"))
    }

    @Test func shownSessionsStayBoundedViaFifoWithoutDroppingRecentOwnership() {
        let router = ComputerUsePreviewRouter(showChat: { _, _, _ in false }, terminal: { _ in nil })

        for i in 0..<70 {
            #expect(router.applies("owner-\(i)", running: true, to: "terminal:t-\(i)"))
        }
        #expect(router.shownSessionCount == 64)

        // Most recent surface ownership is preserved; stale non-running session is rejected.
        #expect(!router.applies("stale", running: false, to: "terminal:t-69"))
        #expect(router.applies("owner-69", running: false, to: "terminal:t-69"))
    }

    private static func clearPayload(session: String, chat: String) -> JSONValue {
        .object([
            "session": .string(session),
            "surface": .object(["chat": .string(chat)]),
        ])
    }

    @Test func repeatedSetAndClearBelowCapacityBoundsQueueAndPreservesFifoOrder() {
        var replayed: [String] = []
        let router = ComputerUsePreviewRouter(
            showChat: { chat, card, _ in
                if card != nil { replayed.append(chat) }
                return false
            },
            terminal: { _ in nil }
        )

        // Keep one anchor card live while churning 200 set+nil cycles below capacity (32).
        router.take(Self.payload(session: "s-anchor", chat: "c-anchor"))
        for i in 0..<200 {
            router.take(Self.payload(session: "s-tmp-\(i)", chat: "c-tmp-\(i)"))
            router.take(Self.clearPayload(session: "s-tmp-\(i)", chat: "c-tmp-\(i)"))
            #expect(router.chatCardCount == 1)
            #expect(router.chatCardQueuedSlotCount <= 64)
        }

        // Fill remaining 31 slots plus 1 extra to trigger eviction: anchor must be evicted first.
        for i in 0..<32 {
            router.take(Self.payload(session: "s-fill-\(i)", chat: "c-fill-\(i)"))
        }
        #expect(router.chatCardCount == 32)
        #expect(router.chatCardQueuedSlotCount <= 64)

        replayed.removeAll()
        router.replayChats()
        let replayedSet = Set(replayed)
        #expect(!replayedSet.contains("c-anchor"))
        #expect(replayedSet.contains("c-fill-0"))
        #expect(replayedSet.contains("c-fill-31"))

        // Clearing all live cards immediately resets queue slots to zero.
        for i in 0..<32 {
            router.take(Self.clearPayload(session: "s-fill-\(i)", chat: "c-fill-\(i)"))
        }
        #expect(router.chatCardCount == 0)
        #expect(router.chatCardQueuedSlotCount == 0)
    }
}
