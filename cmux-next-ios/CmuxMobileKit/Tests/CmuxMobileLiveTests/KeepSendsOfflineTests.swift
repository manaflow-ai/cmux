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

#if canImport(CmuxMobileLinkFFI)
    @MainActor
    final class FakeMailbox: HeldSendMailbox {
        var sends: [HeldSend] = []
        var applied = true

        func holdsSends(macID: String) -> Bool { true }

        func holdSend(_ send: HeldSend) async -> Bool {
            sends.append(send)
            return applied
        }
    }
#endif

    func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("keep-sends-\(UUID().uuidString)", isDirectory: true)
    }

    func openChat(_ mac: Mac, directory: URL, mailbox: AnyObject? = nil) async throws
        -> (AcpmuxHub, MockMacLink, AcpmuxSessionSource, AgentChatStore) {
        let link = ChatPromptBlipTests.link(mac)
        let hub = AcpmuxHub()
        hub.keepsSendsOffline = { true }
        hub.heldSendsDirectory = directory
#if canImport(CmuxMobileLinkFFI)
        hub.heldSendMailbox = mailbox as? any HeldSendMailbox
#endif
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)
        for _ in 0..<200 { await Task.yield() }
        return (hub, link, source, store)
    }

    func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() { await Task.yield() }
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
        var kept = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", tabID: "s1", directory: folder))
        #expect(kept.load().map(\.text) == ["first", "second"], "kept on disk")

        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { mac.prompts.count == 2 }
        for _ in 0..<200 { await Task.yield() }
        #expect(mac.prompts.map(\.text) == ["first", "second"], "in order, each once")
        #expect(store.returnedDraft == nil)
        #expect(kept.load().isEmpty, "answered sends leave the disk")
    }

    @Test func sendsKeptByAKilledRunGoAgainAsResendsInTapOrder() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var previous = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", tabID: "s1", directory: folder))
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
        var kept = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", tabID: "s1", directory: folder))
        #expect(kept.load().isEmpty)
    }

#if canImport(CmuxMobileLinkFFI)
    @Test func anOfflineTextSendGoesToTheMailboxAndEndsOnDisk() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mailbox = FakeMailbox()
        let (hub, _, source, store) = try await openChat(mac, directory: folder, mailbox: mailbox)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil)
        store.send(prompt: "queued on the Mac")

        await settle { mailbox.sends.count == 1 }
        #expect(mailbox.sends.map(\.text) == ["queued on the Mac"])
        #expect(source.heldPrompts.isEmpty)
        let kept = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", tabID: "s1", directory: folder))
        #expect(kept.load().isEmpty)
    }

    @Test func offlineMailboxSendsStayInTapOrder() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mailbox = FakeMailbox()
        let (hub, _, source, store) = try await openChat(mac, directory: folder, mailbox: mailbox)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil)
        store.send(prompt: "one")
        store.send(prompt: "two")
        store.send(prompt: "three")

        await settle { mailbox.sends.count == 3 }
        #expect(mailbox.sends.map(\.text) == ["one", "two", "three"])
        #expect(source.heldPrompts.isEmpty)
    }

    @Test func anUnappliedMailboxSendFallsBackToTheLinkOnce() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mailbox = FakeMailbox()
        mailbox.applied = false
        let (hub, link, source, store) = try await openChat(mac, directory: folder, mailbox: mailbox)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil)
        store.send(prompt: "fallback")

        await settle { mailbox.sends.count == 1 && source.heldPrompts.count == 1 }
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { mac.prompts.count == 1 }
        #expect(mailbox.sends.count == 1)
        #expect(mac.prompts.map(\.text) == ["fallback"])
        #expect(mac.prompts.first?.resend == true)
    }

    @Test func anAttachmentNeverGoesToTheMailbox() async throws {
        let mac = Mac()
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mailbox = FakeMailbox()
        let (hub, _, _, store) = try await openChat(mac, directory: folder, mailbox: mailbox)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil)
        store.send(prompt: "with a file", attachments: [AgentAttachment(id: "file", kind: .file,
                                                                           name: "notes.txt", data: Data("notes".utf8))])

        await settle { store.returnedDraft != nil }
        #expect(mailbox.sends.isEmpty)
    }
#endif
}
