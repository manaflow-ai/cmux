import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The Mac refuses this iPhone's agent chats on its acpmux channel: the person removed the phone
/// from the Mac (`device.revoked`), its daemon is older than the phone's lane (`daemon.outdated`),
/// its cmux is finishing an update (`acpmux.outdated`, `daemon.updating`), or Chief's lane there
/// takes this iPhone's chats only with Full access on (`chief.separate_agent_service`,
/// `chief.owner_outdated`) or could not confirm this iPhone's access (`chief.access_unconfirmed`).
/// Each request then
/// comes back refused, the Mac's English
/// in `error.message` and the reason in `error.data.reason`. Every place the phone says such a
/// refusal (a message that came back, a chat's status, details and hand-off, the Chats list and
/// its actions, the chat menu, Toggle Terminal and Chat, a new chat's start) says the phone's own
/// sentence naming the chat's Mac, never the Mac's English.
@MainActor
@Suite struct AgentChatsRefusedForThisIPhoneTests {
    static let refusals: [(reason: String, english: String)] = [
        ("device.revoked", "this phone was removed from this Mac"),
        ("daemon.outdated", "this Mac's cmux daemon is older than this phone's lane"),
        ("acpmux.outdated", "cmux on this Mac is finishing an update; try again in a moment"),
        ("daemon.updating", "cmux on this Mac is finishing an update; try again in a moment"),
        ("chief.separate_agent_service",
         "Chief on this Mac runs on a separate agent service and takes this phone's agent chats only while its Full access is on"),
        ("chief.owner_outdated", "an older cmux runs Chief on this Mac and takes this phone's agent chats only while its Full access is on"),
        ("chief.access_unconfirmed", "cmux on this Mac couldn't confirm this phone's access; open cmux on the Mac, then try again"),
    ]

    /// The Mac's acpmux: it lists and attaches the chat `s1`, lists Claude, and refuses each
    /// method in `refusing` with `reason` and the Mac's English.
    nonisolated static func acpmux(refusing: Set<String>, reason: String, english: String) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            if refusing.contains(method) {
                return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32003,"message":"\#(english)","data":{"reason":"\#(reason)"}}}"#.utf8)]
            }
            switch method {
            case "initialize":
                return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"lane","harness":"claude","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
            case "_acpmux/harnesses":
                return [reply(#"{"defaultHarness":"claude","harnesses":{"claude":{"family":"claude","reported":{"modes":[{"id":"default","name":"Default"},{"id":"bypassPermissions","name":"Bypass Permissions"}]}}}}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    static let summary = AgentSessionSummary(id: "s1", name: "lane", harness: "claude", agentName: "Claude",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")

    /// What a chat's action said when it failed (``AgentFeatureUnavailable``), else nil.
    static func unavailable(_ action: () async throws -> Void) async -> String? {
        do {
            try await action()
        } catch let error as AgentFeatureUnavailable {
            return error.message
        } catch {
            Issue.record("not an AgentFeatureUnavailable: \(error)")
        }
        return nil
    }

    /// What the backend threw for the person (``WorkspaceCreationError``), else nil.
    static func creationError(_ action: () async throws -> Void) async -> WorkspaceCreationError? {
        do {
            try await action()
        } catch let error as WorkspaceCreationError {
            return error
        } catch {
            Issue.record("not a WorkspaceCreationError: \(error)")
        }
        return nil
    }

    /// An open chat: a message the Mac refuses comes back to the composer with the phone's
    /// sentence naming the chat's Mac, and the chat's status, details and hand-off say the same.
    @Test func anOpenChatTheMacRefusesSaysThePhonesSentence() async throws {
        for refusal in Self.refusals {
            let said = try #require(AgentStartCopy.refusal(refusal.reason, mac: "mini"))
            let link = Self.acpmux(refusing: ["session/prompt", "_acpmux/info", "_acpmux/harnesses", "_acpmux/handoff_prepare"],
                                   reason: refusal.reason, english: refusal.english)
            let hub = AcpmuxHub()
            await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
            defer { withExtendedLifetime(hub) {} }
            #expect(hub.isReady)
            let source = hub.source(sessionID: "s1", summary: Self.summary)
            let store = AgentChatStore(source: source)
            try await waitUntil("the chat's history") { !store.isLoadingHistory }

            store.send(prompt: "keep going")
            try await waitUntil("the message back") { store.returnedDraft != nil }
            #expect(store.returnedDraft?.text == "keep going", "\(refusal.reason): the message is not lost")
            #expect(store.clientError == said, "\(refusal.reason)")
            #expect(store.clientError?.contains(refusal.english) == false, "\(refusal.reason)")

            let shown: [(String, String?)] = [
                ("status", await Self.unavailable { _ = try await source.sessionStatus() }),
                ("details", await Self.unavailable { _ = try await source.sessionDetails() }),
                ("hand-off targets", await Self.unavailable { _ = try await source.handoffTargets() }),
                ("hand-off", await Self.unavailable { _ = try await source.prepareHandoff(to: AgentHandoffTarget(id: "codex", name: "Codex")) }),
            ]
            for (path, message) in shown {
                #expect(message == said, "\(refusal.reason): \(path)")
                #expect(message?.contains(refusal.english) == false, "\(refusal.reason): \(path)")
            }
        }
    }

    /// The backend holds its acpmux hub weakly (the Mac session owns it): the suite keeps it.
    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    /// The backend linked to the Mac "Studio Mac" (`m`), its daemon listing AgentChatsLiveTests'
    /// tree (the chat `sess-a` in tab s11) and its acpmux `acpmux`.
    func linked(_ acpmux: MockMacLink) async throws -> (LiveWorkspaceCreationBackend, Workspace) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Studio Mac", isOnline: true)))
        try await waitUntil("the link") { controller.phase.isConnected }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await AgentChatsLiveTests.daemon(AgentChatsLiveTests.Seen()).openChannel(service: "daemon", args: [:]),
                        macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await acpmux.openChannel(service: "acpmux", args: [:]))
        hold.hub = hub
        #expect(hub.isReady)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), workspace)
    }

    /// The Chats list and its actions, the chat menu's Fork and Archive, Open Chat Folder in
    /// Terminal and Toggle Terminal and Chat: each refusal is the phone's sentence naming the Mac.
    @Test func theChatsListAndChatActionsTheMacRefusesSayThePhonesSentence() async throws {
        for refusal in Self.refusals {
            let said = try #require(AgentStartCopy.refusal(refusal.reason, mac: "Studio Mac"))
            let (backend, workspace) = try await linked(Self.acpmux(
                refusing: ["_acpmux/sessions", "_acpmux/archive", "session/cancel", "session/fork", "acp.session.fork",
                           "_acpmux/info", "session/new"],
                reason: refusal.reason, english: refusal.english))
            let tab = try #require(workspace.tabs.first { $0.id == "s11" })
            let chat = AgentChatListing(id: "sess-a", title: "Fix", harness: "claude", cwd: "/x", status: "idle", updatedAt: nil, archived: false)
            let thrown: [(String, WorkspaceCreationError?)] = [
                ("list", await Self.creationError { _ = try await backend.agentChats(on: "m", cursor: nil) }),
                ("unarchive", await Self.creationError { _ = try await backend.setAgentChatArchived(chat, archived: false, on: "m") }),
                ("stop", await Self.creationError { try await backend.stopAgentChat(chat, on: "m") }),
                ("fork", await Self.creationError { _ = try await backend.forkAgentChat(tab, in: workspace) }),
                ("edit and resend", await Self.creationError { _ = try await backend.forkAgentChat(tab, through: 3, in: workspace) }),
                ("archive", await Self.creationError { try await backend.archiveAgentChat(tab, in: workspace) }),
                ("chat folder", await Self.creationError { _ = try await backend.openChatFolderInTerminal(tab, in: workspace) }),
                ("terminal chat", await Self.creationError {
                    _ = try await backend.openTerminalChat(harness: "claude", session: "agent-1", terminalTabID: "s10", on: "m")
                }),
            ]
            for (path, error) in thrown {
                #expect(error?.message == said, "\(refusal.reason): \(path)")
                #expect(error?.isForPerson == true, "\(refusal.reason): \(path)")
                #expect(error?.message.contains(refusal.english) == false, "\(refusal.reason): \(path)")
            }
        }
    }

    /// A new chat's start on the acpmux lane: the Mac refuses its agent list, or the chat's
    /// `session/new`; each is the phone's sentence naming the Mac, never "<Mac> said: …".
    @Test func aNewChatTheMacRefusesSaysThePhonesSentence() async throws {
        for refusal in Self.refusals {
            let said = try #require(AgentStartCopy.refusal(refusal.reason, mac: "Studio Mac"))
            let (listing, _) = try await linked(Self.acpmux(refusing: ["_acpmux/harnesses"],
                                                            reason: refusal.reason, english: refusal.english))
            let catalog = await Self.creationError { _ = try await listing.agentCatalog(on: "m") }
            let (starting, _) = try await linked(Self.acpmux(refusing: ["session/new"],
                                                             reason: refusal.reason, english: refusal.english))
            let start = await Self.creationError {
                _ = try await starting.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me/src/app", macID: "m")
            }
            for (path, error) in [("agents", catalog), ("start", start)] {
                #expect(error?.message == said, "\(refusal.reason): \(path)")
                #expect(error?.isForPerson == true, "\(refusal.reason): \(path)")
                #expect(error?.message.contains(refusal.english) == false, "\(refusal.reason): \(path)")
            }
        }
    }
}
