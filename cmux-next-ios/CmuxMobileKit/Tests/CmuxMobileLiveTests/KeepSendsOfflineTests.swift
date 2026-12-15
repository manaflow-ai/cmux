import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Leo, 2026-12-01: "you can just type and you can just send, and that can eventually just be
/// like caught and, you know, queued up". With sends kept while offline (always on),
/// a send made while the Mac is out of reach waits however long, survives an app kill, and goes
/// once, in order, when the link is back.
@MainActor
@Suite struct KeepSendsOfflineTests {
    typealias Mac = ChatPromptBlipTests.Mac

    static let summary = AgentSessionSummary(id: "s1", name: "lane", harness: "claude", agentName: "Claude",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "mini",
                                             macID: "mac-1", accountID: "acct-1")

    func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("keep-sends-\(UUID().uuidString)", isDirectory: true)
    }

    func openChat(_ mac: Mac, directory: URL) async throws
        -> (AcpmuxHub, MockMacLink, AcpmuxSessionSource, AgentChatStore) {
        let link = ChatPromptBlipTests.link(mac)
        let hub = AcpmuxHub()
        hub.pendingPrompts = .inMemory()
        hub.heldSendsDirectory = directory
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)
        for _ in 0..<200 { await Task.yield() }
        return (hub, link, source, store)
    }

    func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() { await Task.yield() }
    }

    @MainActor final class Mailbox: HeldSendMailbox {
        var posts: [HeldSend] = []
        var result: CheckedContinuation<Bool, Never>?
        var cancelled = false

        func holdsSends(accountID: String, macID: String) -> Bool {
            accountID == "acct-1" && macID == "mac-1"
        }

        func holdSend(_ send: HeldSend) async -> Bool {
            posts.append(send)
            let applied = await withCheckedContinuation { result = $0 }
            cancelled = Task.isCancelled
            return applied
        }

        func finish(applied: Bool) {
            result?.resume(returning: applied)
            result = nil
        }
    }

    @Test func chatMailboxRequiresACapableMacAndAnEligibleSend() {
        #expect(HeldSend.supported(by: ["mailbox-chat-send-v1"]))
        #expect(HeldSend.supported(by: ["mailbox-send-v1"]))
        #expect(!HeldSend.supported(by: ["mailbox-withdraw-v1"]))
        let now = Date()
        var send = HeldSend(macID: "mac-1", sessionID: "s1", promptID: UUID().uuidString.lowercased(),
                            text: String(repeating: "é", count: 2048), steer: true, tappedAt: now)
        #expect(send.canPost(at: now))
        #expect(!send.canPost(at: now.addingTimeInterval(86_400)))
        send.promptID = "legacy-id"
        #expect(!send.canPost(at: now))
    }

    @Test func stopReturnsTextThatCannotFitInTheMailbox() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (hub, _, source, store) = try await openChat(Mac(), directory: folder)
        let mailbox = Mailbox()
        defer { mailbox.finish(applied: false) }
        hub.heldSendMailbox = mailbox
        await hub.bind(nil)
        let text = String(repeating: "é", count: 2049)
        _ = try #require(store.send(prompt: text))
        await settle { source.heldPrompts.count == 1 && store.isRunning }
        store.cancel()
        await settle { store.returnedDraft != nil }
        #expect(mailbox.posts.isEmpty)
        #expect(store.returnedDraft?.text == text)
        #expect(source.heldPrompts.isEmpty)
        var disk = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        #expect(disk.load().isEmpty)
    }

    @Test func onlyAMacAcknowledgementAdvancesTheMailboxInTapOrder() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (hub, link, source, store) = try await openChat(mac, directory: folder)
        let mailbox = Mailbox()
        defer { mailbox.finish(applied: false) }
        hub.heldSendMailbox = mailbox
        await hub.bind(nil)
        let first = try #require(store.send(prompt: "one"))
        let second = try #require(store.send(prompt: "two"))
        await settle { source.heldPrompts.count == 2 && mailbox.result != nil }
        #expect(mailbox.posts.map(\.promptID) == [first])
        var disk = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        #expect(disk.load().map(\.promptID) == [first, second])
        mailbox.finish(applied: true)
        await settle { mailbox.posts.count == 2 }
        #expect(mailbox.posts.map(\.promptID) == [first, second])
        #expect(disk.load().map(\.promptID) == [second])
        mailbox.finish(applied: false)
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { !mac.prompts.isEmpty && disk.load().isEmpty }
        #expect(mac.prompts.map(\.promptID) == [second])
        #expect(mac.prompts.first?.resend == true)
        #expect(disk.load().isEmpty)
    }

    @Test func closingTheMacSessionCancelsDeliveryAndIgnoresLateAcknowledgement() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (hub, _, source, store) = try await openChat(Mac(), directory: folder)
        let mailbox = Mailbox()
        defer { mailbox.finish(applied: false) }
        hub.heldSendMailbox = mailbox
        await hub.bind(nil)
        let first = try #require(store.send(prompt: "one"))
        let second = try #require(store.send(prompt: "two"))
        await settle { mailbox.result != nil && source.heldPrompts.count == 2 }
        hub.cancelWaiters()
        mailbox.finish(applied: true)
        await settle { mailbox.cancelled }
        #expect(mailbox.cancelled)
        #expect(hub.heldSendMailbox == nil)
        #expect(mailbox.posts.map(\.promptID) == [first])
        var disk = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        #expect(disk.load().map(\.promptID) == [first, second])
    }

    @Test func reconnectWhileTheRestoredPostIsPendingReusesItsIDAndIgnoresLateAcknowledgement() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = AcpmuxHub()
        hub.heldSendsDirectory = folder
        let mailbox = Mailbox()
        defer { mailbox.finish(applied: false) }
        hub.heldSendMailbox = mailbox
        let first = UUID().uuidString.lowercased()
        let tapped = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        var disk = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        disk.put(.init(promptID: first, text: "one", steer: true, tappedMs: tapped.timeIntervalSince1970 * 1000,
                       blocks: [.object(["type": .string("text"), "text": .string("one")])]))
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)
        let second = try #require(store.send(prompt: "two"))
        await settle { mailbox.result != nil && source.heldPrompts.count == 2 }
        #expect(mailbox.posts == [HeldSend(macID: "mac-1", sessionID: "s1", promptID: first, text: "one", steer: true, tappedAt: tapped)])
        let mac = Mac()
        let link = ChatPromptBlipTests.link(mac)
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        mailbox.finish(applied: true)
        await settle { mac.prompts.count == 2 && disk.load().isEmpty }
        #expect(mac.prompts.map(\.promptID) == [first, second])
        #expect(mac.prompts.first?.resend == true)
        #expect(disk.load().isEmpty)
    }

    @Test func aSendWaitsPastTheWindowWhileOfflineAndGoesOnceTheLinkIsBack() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (hub, link, source, store) = try await openChat(mac, directory: folder)
        defer { withExtendedLifetime(hub) {} }
        source.heldPromptWindow = .milliseconds(50)
        await hub.bind(nil)
        store.send(prompt: "first")
        store.send(prompt: "second")
        await settle { source.heldPrompts.count == 2 }
        try await Task.sleep(for: .milliseconds(200)) // test: well past the shortened window
        for _ in 0..<200 { await Task.yield() }
        #expect(source.heldPrompts.map(\.text) == ["first", "second"], "nothing comes back while offline")
        #expect(store.returnedDraft == nil)
        var kept = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        #expect(kept.load().map(\.text) == ["first", "second"], "kept on disk")
        #expect(hub.pendingPrompts.count == 0)

        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { mac.prompts.count == 2 }
        for _ in 0..<200 { await Task.yield() }
        #expect(mac.prompts.map(\.text) == ["first", "second"], "in order, each once")
        #expect(store.returnedDraft == nil)
        #expect(kept.load().isEmpty, "answered sends leave the disk")
    }

    @Test func aRestoredSendHasOneOwnerEvenWhenTheOldPendingStoreContainsIt() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var previous = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        let key = try #require(AgentTranscriptCache.key(accountID: "acct-1", macID: "mac-1", tabID: "s1"))
        let hub = AcpmuxHub()
        hub.heldSendsDirectory = folder
        hub.pendingPrompts = .inMemory()
        hub.pendingPrompts.save(key, [.init(promptID: "p1", text: "one", steer: false, at: Date())])
        previous.put(.init(promptID: "p1", text: "one", steer: false, tappedMs: 1_000,
                           blocks: [.object(["type": .string("text"), "text": .string("one")])]))
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)
        #expect(source.shown.map(\.promptID) == ["p1"])
        #expect(hub.pendingPrompts.count == 0)
        let mac = Mac()
        let link = ChatPromptBlipTests.link(mac)
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { !mac.prompts.isEmpty && previous.load().isEmpty }
        #expect(mac.prompts.map(\.promptID) == ["p1"])
        #expect(store.returnedDraft == nil)
    }

    @Test func aReplacementSessionInTheSameTabCannotReplayTheOriginalSend() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = AcpmuxHub()
        hub.heldSendsDirectory = folder
        hub.pendingPrompts = .inMemory()
        let original = hub.source(sessionID: "original", summary: Self.summary)
        original.send(.prompt(text: "private", attachments: [], steer: false, promptID: "p1", resend: false))
        await settle { original.heldPrompts.count == 1 }
        let replacement = hub.source(sessionID: "replacement", summary: Self.summary)
        #expect(replacement.shown.isEmpty)
        #expect(replacement.heldPrompts.isEmpty)
        replacement.send(.prompt(text: "next", attachments: [], steer: false, promptID: "p2", resend: false))
        await settle { replacement.heldPrompts.count == 1 }
        let reopened = AcpmuxHub()
        reopened.heldSendsDirectory = folder
        reopened.pendingPrompts = .inMemory()
        #expect(reopened.source(sessionID: "original", summary: Self.summary).heldPrompts.map(\.text) == ["private"])
        #expect(reopened.source(sessionID: "replacement", summary: Self.summary).heldPrompts.map(\.text) == ["next"])
    }

    @Test func reopeningAfterReplayOverflowSharesOneOrderedOutbox() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = Mac()
        let link = ChatPromptBlipTests.link(mac)
        let hub = AcpmuxHub()
        hub.heldSendsDirectory = folder
        hub.pendingPrompts = .inMemory()
        let original = hub.source(sessionID: "s1", summary: Self.summary)
        original.send(.prompt(text: "first", attachments: [], steer: false, promptID: "p1", resend: false))
        await settle { original.heldPrompts.count == 1 }
        for _ in 0...AcpmuxSessionSource.replayEventLimit {
            hub.emitLocal(.turnStarted(turnId: "t0", at: Date()), sessionID: "s1")
        }
        let reopened = hub.source(sessionID: "s1", summary: Self.summary)
        try #require(reopened !== original)
        #expect(reopened.heldPrompts.isEmpty)
        #expect(reopened.shown.map(\.text) == ["first"])
        reopened.send(.prompt(text: "second", attachments: [], steer: false, promptID: "p2", resend: false))
        await settle { original.heldPrompts.count == 2 }
        #expect(reopened.shown.map(\.text) == ["first", "second"])
        var disk = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        #expect(disk.load().map(\.text) == ["first", "second"])
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { mac.prompts.count >= 2 && disk.load().isEmpty }
        #expect(mac.prompts.map(\.text) == ["first", "second"])
        #expect(disk.load().isEmpty)
        withExtendedLifetime(reopened) {}
    }

    @Test func sendsKeptByAKilledRunGoAgainAsResendsInTapOrder() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var previous = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        func text(_ value: String) -> [JSONValue] { [.object(["type": .string("text"), "text": .string(value)])] }
        previous.put(.init(promptID: "p2", text: "two", steer: false, tappedMs: 2_000, blocks: text("two")))
        previous.put(.init(promptID: "p1", text: "one", steer: false, tappedMs: 1_000, blocks: text("one")))
        previous.put(.init(promptID: "p3", text: "with photo", steer: false, tappedMs: 3_000, blocks: nil))

        let (hub, _, _, store) = try await openChat(mac, directory: folder)
        defer { withExtendedLifetime(hub) {} }
        await settle { mac.prompts.count == 2 }
        for _ in 0..<200 { await Task.yield() }
        #expect(mac.prompts.map(\.text) == ["one", "two"])
        #expect(mac.prompts.allSatisfy { $0.resend }, "acpmux runs a promptId once")
        #expect(store.returnedDraft?.text == "with photo", "a send whose photo was not kept comes back")
        var kept = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: folder))
        #expect(kept.load().isEmpty)
    }
}
