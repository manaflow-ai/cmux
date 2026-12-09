import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// T45 fix-forward (Aziz: "Everything should be allowed by default"): a chat start the Mac's acpmux
/// refuses for its folder's trust (`trust.pending` for a folder nobody answered for, `trust.untrusted`
/// for one the person marked Don't Trust) carries the Mac's trust question (``FolderTrustAsk``), and
/// the phone's Trust Folder records `trusted` on that Mac (`acp.trust.set`) before the start goes
/// on. Before, New Task, New Agent Chat With… and a new chat tab on an older Mac only refused.
@MainActor
@Suite struct FolderTrustStartTests {
    /// A Mac whose acpmux refuses `session/new` for `reason` in any folder until it is trusted.
    /// `decided`: the person's own Don't Trust on that Mac (`acp.trust.get`); `trust.untrusted` with
    /// none is the agent's own level. `trustRefusal`: `acp.trust.set` is refused with that reason.
    /// `links`: folders that are links on the Mac, to the folder each resolves to; acpmux keys trust
    /// by the resolved folder and names it in a refusal (`data.cwd`) and in `acp.trust.get`.
    nonisolated static func acpmux(_ seen: NoFolderAgentStartTests.Seen, reason: String, decided: Bool = false,
                                   trustRefusal: String? = nil, links: [String: String] = [:]) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            seen.acpmux(method, params)
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            func resolved(_ cwd: String?) -> String { cwd.map { links[$0] ?? $0 } ?? "" }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[]}"#)]
            case "_acpmux/harnesses":
                return [reply(#"{"defaultHarness":"claude","harnesses":{"claude":{"argv":["claude-agent-acp"],"family":"claude"}}}"#)]
            case "session/new":
                let cwd = resolved(params["cwd"] as? String)
                let trusted = seen.acpmuxCalls.contains {
                    $0.0 == "acp.trust.set" && resolved($0.1["cwd"] as? String) == cwd && $0.1["level"] as? String == "trusted"
                }
                if trusted { return [reply(#"{"sessionId":"sess-new"}"#)] }
                return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"Folder is not trusted","data":{"reason":"\#(reason)","cwd":"\#(cwd)"}}}"#.utf8)]
            case "acp.trust.get":
                let cwd = resolved(params["cwd"] as? String)
                return [reply(decided ? #"{"cwd":"\#(cwd)","level":"untrusted","decided":true}"# : #"{"cwd":"\#(cwd)","level":"untrusted","decided":false}"#)]
            case "acp.trust.set" where trustRefusal != nil:
                return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"\#(trustRefusal ?? ""): the folder's trust is answered only in the app","data":{"reason":"\#(trustRefusal ?? "")"}}}"#.utf8)]
            default: return [reply("{}")]
            }
        }
    }

    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    func connected(_ seen: NoFolderAgentStartTests.Seen, reason: String, decided: Bool = false,
                   trustRefusal: String? = nil, links: [String: String] = [:]) async throws -> (LiveWorkspaceCreationBackend, Workspace) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await NoFolderAgentStartTests.daemon(seen, answers: true).openChannel(service: "daemon", args: [:]),
                        macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen, reason: reason, decided: decided, trustRefusal: trustRefusal, links: links)
            .openChannel(service: "acpmux", args: [:]))
        hold.hub = hub
        #expect(hub.isReady)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), workspace)
    }

    /// The refusal carries the question (the Don't Trust one marked), is the person's to read and
    /// safe to retry; Trust Folder records `trusted` for that folder and the start then goes on.
    @Test(arguments: zip(["trust.pending", "trust.untrusted"], [false, true]))
    func aStartRefusedForTrustCarriesTheQuestion(reason: String, marked: Bool) async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: reason, decided: marked)
        do {
            _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me/app", macID: "m")
            Issue.record("a chat started in a folder the Mac refused")
        } catch let error as WorkspaceCreationError {
            let ask = try #require(error.trustAsk)
            #expect(ask.macID == "m" && ask.folder == "/Users/me/app" && ask.folderName == "app")
            #expect(ask.marked == marked)
            #expect(!ask.home)
            #expect(ask.notRecorded == AgentStartCopy.trustNotRecorded("Mac"), "a second refusal after Trust Folder says the Mac didn't record it")
            #expect(error.isForPerson && error.retrySafe && !error.mayHaveStarted)
            #expect(error.message == (marked ? LiveWorkspaceCreationBackend.markedUntrusted(folder: "app")
                                             : LiveWorkspaceCreationBackend.notTrustedYet(folder: "app", agent: ask.agent)))
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" }, "nothing is trusted without the person's answer")
        try await backend.trustFolder("/Users/me/app", on: "m")
        let set = try #require(seen.acpmuxCalls.first { $0.0 == "acp.trust.set" })
        #expect(set.1["cwd"] as? String == "/Users/me/app")
        #expect(set.1["level"] as? String == "trusted")
        let (harness, session) = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me/app", macID: "m")
        #expect(harness == "claude" && session == "sess-new")
    }

    /// A new chat tab on a Mac that starts it before the tab opens, through
    /// ``WorkspaceCreator/askingTrust(parking:_:)`` (the page's own paths: ``FolderTrustTabTests``):
    /// asked once, Trust Folder recorded for the folder the Mac gave, and the tab opens.
    @Test func aNewChatTabAsksAndOpensAfterTrustFolder() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, workspace) = try await connected(seen, reason: "trust.pending")
        let defaults = try #require(UserDefaults(suiteName: "FolderTrustStartTests-\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return .trust }
        let tab = try await creator.askingTrust { try await backend.createTab(.agent(AgentChatStart()), in: workspace) }
        #expect(tab.id == "s11")
        #expect(asked.map(\.folder) == [NoFolderAgentStartTests.agentHome])
        #expect(asked.map(\.marked) == [false])
        #expect(seen.acpmuxCalls.filter { $0.0 == "acp.trust.set" }.compactMap { $0.1["cwd"] as? String } == [NoFolderAgentStartTests.agentHome])
        #expect(seen.acpmuxCalls.filter { $0.0 == "session/new" }.count == 2)
    }

    /// Not Now: nothing recorded, the tab doesn't open, and the refusal says why.
    @Test func notNowLeavesTheFolderAsItWas() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, workspace) = try await connected(seen, reason: "trust.untrusted", decided: true)
        let defaults = try #require(UserDefaults(suiteName: "FolderTrustStartTests-\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults)
        creator.askTrust = { _ in .notNow }
        do {
            _ = try await creator.askingTrust { try await backend.createTab(.agent(AgentChatStart()), in: workspace) }
            Issue.record("a chat tab opened in a folder the person kept Don't Trust")
        } catch let error as WorkspaceCreationError {
            #expect(error.trustAsk?.marked == true)
            #expect(error.message == LiveWorkspaceCreationBackend.markedUntrusted(folder: "wk1"))
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" })
        #expect(!seen.daemonLines.contains { $0["cmd"] as? String == "new-conversation-tab" })
    }

    /// Review of #75803 at bb223349: acpmux says `trust.untrusted` for the agent's own level too
    /// (Codex's `trust_level = "untrusted"`), with no decision of the person's. That is the plain
    /// question, never "You marked … Don't Trust": `marked` is the Mac's own record (`acp.trust.get`).
    @Test func anAgentsOwnUntrustedLevelIsThePlainQuestion() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.untrusted", decided: false)
        do {
            _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me/app", macID: "m")
            Issue.record("a chat started in a folder the Mac refused")
        } catch let error as WorkspaceCreationError {
            let ask = try #require(error.trustAsk, "the question is asked")
            #expect(!ask.marked, "the person marked nothing")
            #expect(error.message == LiveWorkspaceCreationBackend.notTrustedYet(folder: "app", agent: ask.agent))
            #expect(!error.message.contains("You marked"))
        }
        let read = try #require(seen.acpmuxCalls.first { $0.0 == "acp.trust.get" }, "the Mac's own record is read")
        #expect(read.1["cwd"] as? String == "/Users/me/app")
    }

    /// Review of #75803 at bb223349 (blocker): a start refused in `/` or a folder above the Mac's
    /// home folder carries no question, so one tap can't trust it (no answer on the Mac starts a
    /// chat there); the refusal is plain and says what to do. Review at fe8c383a: a user's home
    /// folder asks too, as the Mac's pane does, "Start in this home folder?" first (`home`), and so
    /// does a folder the phone can't place against a home (another volume), whose Trust Folder the
    /// Mac's own home rule judges. A project folder asks as before.
    @Test(arguments: [
        ("/", false, false), ("/Users", false, false), ("/Users/", false, false), ("/users", false, false),
        ("/Users/me", true, true), ("/Users/me/", true, true), ("/Users/ME", true, true), ("/Users/other", true, true),
        ("/Users/me/app", true, false), ("/Volumes/Data/app", true, false),
    ])
    func whichStartsAskTheQuestion(folder: String, asks: Bool, home: Bool) async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending")
        do {
            _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: folder, macID: "m")
            Issue.record("a chat started in a folder the Mac refused")
        } catch let error as WorkspaceCreationError {
            #expect((error.trustAsk != nil) == asks, "\(folder): asks \(asks)")
            #expect(error.trustAsk?.home ?? false == home, "\(folder): the home question first \(home)")
            #expect(error.isForPerson)
            if !asks {
                #expect(!error.message.contains("when it asks"), "\(folder): never points at a question that won't come")
            }
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" })
    }

    /// The refusals' words: above the home folder the Mac's own, with no question; a home folder,
    /// whoever's, by its name, never "your home folder" (the phone can't tell it is this Mac user's,
    /// review of #75803 at fe8c383a); a folder on another volume as any folder.
    @Test func theRefusalsSayWhatToDo() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending")
        func refusal(_ folder: String) async -> WorkspaceCreationError? {
            do {
                _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: folder, macID: "m")
                return nil
            } catch {
                return error as? WorkspaceCreationError
            }
        }
        let root = await refusal("/")
        #expect(root?.trustAsk == nil)
        #expect(root?.message == "Chats can’t start in /. Choose another folder instead.")
        let above = await refusal("/Users")
        #expect(above?.trustAsk == nil)
        #expect(above?.message == AgentStartCopy.aboveHome("/Users"))
        for (folder, name) in [("/Users/me", "me"), ("/Users/other", "other")] {
            let home = await refusal(folder)
            #expect(home?.trustAsk?.home == true && home?.trustAsk?.folder == folder, "\(folder)")
            #expect(home?.message == "Claude Code isn't trusted in \(name) yet, so it didn't start. Choose Trust Folder when it asks to start there.")
            #expect(home?.message.contains("your home folder") == false, "\(folder): not the person's own, as far as the phone knows")
        }
        let volume = await refusal("/Volumes/Data/app")
        #expect(volume?.trustAsk?.folder == "/Volumes/Data/app" && volume?.trustAsk?.home == false)
        #expect(volume?.message == "Claude Code isn't trusted in app yet, so it didn't start. Choose Trust Folder when it asks to start there.")
    }

    /// Review of #75803 at f0457a8a: a refusal in `/` or above the home folder offers no Retry (no
    /// answer on the Mac makes a chat start there); in the home folder, a folder the phone can't
    /// place and a project folder it does (trusted on the Mac, or by the question, Retry starts it).
    @Test func retryOnlyWhereTrustingTheFolderLetsItStart() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending")
        for (folder, retry) in [("/", false), ("/Users", false), ("/Users/me", true), ("/Volumes/Data/app", true), ("/Users/me/app", true)] {
            do {
                _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: folder, macID: "m")
                Issue.record("\(folder): a chat started in a folder the Mac refused")
            } catch let error as WorkspaceCreationError {
                #expect(error.retrySafe == retry, "\(folder): Retry \(retry)")
            }
        }
    }

    /// Review of #75803 at f0457a8a: a user's home folder (`/Users/<name>`, `/home/<name>`) is the
    /// home folder whoever's it is, never placed by the Mac's folders the phone knows (a remote
    /// machine's `/home/ubuntu` tabs). A `/./` part doesn't make the home folder another folder.
    /// Each case the reviews named: `/`, above the home folder, the home folder, a project folder,
    /// another volume, and a path the phone can't read (asked; the Mac's home rule judges it).
    @Test func whereEachFolderSits() {
        typealias Backend = LiveWorkspaceCreationBackend
        #expect(Backend.trustPlace(of: "/") == .aboveHome)
        #expect(Backend.trustPlace(of: "/Users") == .aboveHome)
        #expect(Backend.trustPlace(of: "/home/") == .aboveHome)
        #expect(Backend.trustPlace(of: "/Users/aziz") == .home)
        #expect(Backend.trustPlace(of: "/Users/aziz/") == .home)
        #expect(Backend.trustPlace(of: "/Users/./me") == .home)
        #expect(Backend.trustPlace(of: "//Users/./me/") == .home)
        #expect(Backend.trustPlace(of: "/home/ubuntu") == .home)
        #expect(Backend.trustPlace(of: "/Users/aziz/app") == .other, "a folder in it is still asked about")
        #expect(Backend.trustPlace(of: "/Users/Shared") == .other, "the shared folder is no one's home")
        #expect(Backend.trustPlace(of: "/Volumes/Data/app") == .other)
        #expect(Backend.trustPlace(of: "/Users/me/../other") == .unknown)
        #expect(Backend.trustPlace(of: "relative/app") == .unknown)
        #expect(Backend.refusedFolder("/Users/me", asked: "/Users/me/link") == "/Users/me", "the folder the Mac resolved")
        #expect(Backend.refusedFolder(nil, asked: "/Users/me/app") == "/Users/me/app", "an older Mac names none")
        #expect(Backend.refusedFolder("", asked: "/Users/me/app") == "/Users/me/app")
    }

    /// Review of #75803 at fe8c383a: the phone placed a folder by its path text, while acpmux
    /// resolves links. A link to `/` (or a folder above the home folders) is `/`: no question, no
    /// Retry, and Trust Folder for it is never sent. A link to the home folder is the home folder:
    /// asked as one ("Start in this home folder?" first), and recorded for the folder it resolves
    /// to, only with the person's choice.
    @Test func aLinkIsJudgedAsTheFolderTheMacResolvesItTo() async throws {
        let links = ["/Users/me/root": "/", "/Users/me/homes": "/Users", "/Volumes/Data/me": "/Users/me"]
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending", links: links)
        for (link, target) in [("/Users/me/root", "/"), ("/Users/me/homes", "/Users")] {
            do {
                _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: link, macID: "m")
                Issue.record("\(link): a chat started in a folder the Mac refused")
            } catch let error as WorkspaceCreationError {
                #expect(error.trustAsk == nil, "\(link) is \(target): never asked about")
                #expect(!error.retrySafe, "\(link)")
                #expect(error.message == AgentStartCopy.aboveHome(target), "\(link)")
            }
            do {
                try await backend.trustFolder(link, on: "m", homeConfirmed: true)
                Issue.record("\(link): Trust Folder was recorded")
            } catch let error as WorkspaceCreationError {
                #expect(error.message == AgentStartCopy.aboveHome(target), "\(link)")
            }
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" }, "nothing above the home folders reached the Mac")
        do {
            _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Volumes/Data/me", macID: "m")
            Issue.record("a chat started in a folder the Mac refused")
        } catch let error as WorkspaceCreationError {
            let ask = try #require(error.trustAsk)
            #expect(ask.folder == "/Users/me" && ask.home, "the home folder the link resolves to")
        }
        do {
            try await backend.trustFolder("/Volumes/Data/me", on: "m")
            Issue.record("the home folder was trusted without the person's choice")
        } catch let error as WorkspaceCreationError {
            #expect(error.message == AgentStartCopy.homeTrustNotRecorded)
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" })
        try await backend.trustFolder("/Volumes/Data/me", on: "m", homeConfirmed: true)
        let set = try #require(seen.acpmuxCalls.first { $0.0 == "acp.trust.set" })
        #expect(set.1["cwd"] as? String == "/Users/me" && set.1["homeConfirmed"] as? Bool == true)
    }

    /// A link to a project folder: asked about, and Trust Folder recorded, for the folder the Mac
    /// resolved (its key for the folder's trust); the start in the link then goes on.
    @Test func aLinkToAProjectIsTrustedAsTheMacResolvesIt() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending", links: ["/Users/me/app": "/Users/me/code/app"])
        let defaults = try #require(UserDefaults(suiteName: "FolderTrustStartTests-\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return .trust }
        let (_, session) = try await creator.askingTrust {
            try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me/app", macID: "m")
        }
        #expect(session == "sess-new")
        #expect(asked.map(\.folder) == ["/Users/me/code/app"])
        #expect(asked.map(\.folderName) == ["app"])
        #expect(seen.acpmuxCalls.filter { $0.0 == "acp.trust.set" }.compactMap { $0.1["cwd"] as? String } == ["/Users/me/code/app"])
    }

    /// Review of #75803 at fe8c383a: New Task in a home folder asks "Start in this home folder?",
    /// then the trust question, and Trust Folder goes out with the person's choice
    /// (`homeConfirmed`), as the Mac's pane sends it; the start then goes on.
    @Test func aHomeFolderStartGoesOnWithThePersonsChoice() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending")
        let defaults = try #require(UserDefaults(suiteName: "FolderTrustStartTests-\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return .trust }
        let (_, session) = try await creator.askingTrust {
            try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: "/Users/me", macID: "m")
        }
        #expect(session == "sess-new")
        #expect(asked.map(\.home) == [true])
        let set = try #require(seen.acpmuxCalls.first { $0.0 == "acp.trust.set" })
        #expect(set.1["cwd"] as? String == "/Users/me" && set.1["homeConfirmed"] as? Bool == true)
    }

    /// Review of #75803 at bb223349: with this iPhone's Full access off, the Mac serves it as a web
    /// page and refuses `acp.trust.set` (`trust.remote`). The person reads what happened and what to
    /// do, in their words, never "Something went wrong" or an internal name; the same on a tab's
    /// chat started from its first message (the acpmux channel of a Mac without the app tab's trust).
    @Test func aTrustFolderTheMacWontRecordSaysWhy() async throws {
        for (refusal, words) in [("trust.remote", AgentStartCopy.trustNotRecordedFullAccess("Mac")),
                                 ("path.invalid", AgentStartCopy.trustNotRecorded("Mac")),
                                 // The Mac's own home rule (cmux#78002), for a folder the phone placed otherwise.
                                 ("trust.above_home", AgentStartCopy.aboveHome("/Users/me/app")),
                                 ("trust.home_unconfirmed", AgentStartCopy.homeTrustNotRecorded)] {
            let seen = NoFolderAgentStartTests.Seen()
            let (backend, _) = try await connected(seen, reason: "trust.pending", trustRefusal: refusal)
            let records: [@MainActor () async throws -> Void] = [
                { try await backend.trustFolder("/Users/me/app", on: "m") },
                { try await backend.trustAppTabFolder("/Users/me/app", tabID: "s11", macID: "m") },
            ]
            for record in records {
                do {
                    try await record()
                    Issue.record("\(refusal): Trust Folder went through")
                } catch let error as WorkspaceCreationError {
                    #expect(error.isForPerson, "\(refusal)")
                    #expect(error.message == words)
                    #expect(UserFacingError.message(error) == words)
                    #expect(!error.message.contains(refusal) && !error.message.localizedCaseInsensitiveContains("acpmux"))
                } catch {
                    Issue.record("\(refusal): not in the person's words: \(error)")
                }
            }
        }
        #expect(AgentStartCopy.trustNotRecordedFullAccess("Mac")
                == "Mac didn't record Trust Folder for this iPhone. Trust the folder on the Mac, or turn on Full access for this iPhone in the Mac's Settings > Devices.")
    }

    /// Review of #75803 at f0457a8a: Trust Folder the phone doesn't record for the home folder (no
    /// "Start in your home folder?" there), or the Mac refuses for it (`trust.home_unconfirmed`),
    /// says that. It said "Not sent: the chat didn't start in your home folder", untrue after a
    /// Trust Folder tap, and "Not sent: Not sent: …" in a chat tab, which puts "Not sent:" before it.
    @Test func aHomeFolderTrustFolderNotRecordedSaysSo() async throws {
        #expect(AgentStartCopy.homeTrustNotRecorded
                == "Trust Folder can't be recorded for your home folder from this iPhone. Choose another folder, or trust it on the Mac.")
        for (folder, refusal) in [("/Users/me", nil), ("/Users/me/app", "trust.home_unconfirmed")] as [(String, String?)] {
            let seen = NoFolderAgentStartTests.Seen()
            let (backend, _) = try await connected(seen, reason: "trust.pending", trustRefusal: refusal)
            do {
                try await backend.trustFolder(folder, on: "m")
                Issue.record("\(folder): Trust Folder went through")
            } catch let error as WorkspaceCreationError {
                #expect(error.isForPerson)
                #expect(error.message == AgentStartCopy.homeTrustNotRecorded, "\(folder)")
                #expect(!error.message.contains("Not sent") && !error.message.contains("didn't start"), "\(folder)")
            }
        }
    }

    /// Review of #75803 at bb223349 (blocker), where Trust Folder is recorded: `acp.trust.set`
    /// checks no home rule, so the phone never sends it for `/`, a folder above the Mac's home
    /// folder or the home folder itself, unless the person chose the home folder ("Start in your
    /// home folder?", an app tab's `homeConfirmed`). A project folder is recorded as before.
    @Test func trustFolderIsNeverRecordedForTheRootAboveTheHomeOrAnUnchosenHome() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending")
        let refused: [(String, @MainActor () async throws -> Void)] = [
            ("/", { try await backend.trustFolder("/", on: "m") }),
            ("/Users", { try await backend.trustFolder("/Users", on: "m") }),
            ("/Users/me", { try await backend.trustFolder("/Users/me", on: "m") }),
            ("/Users/me/", { try await backend.trustAppTabFolder("/Users/me/", tabID: "s11", macID: "m") }),
            ("/", { try await backend.trustAppTabFolder("/", tabID: "s11", macID: "m", homeConfirmed: true) }),
        ]
        for (folder, record) in refused {
            do {
                try await record()
                Issue.record("\(folder): Trust Folder was recorded")
            } catch let error as WorkspaceCreationError {
                #expect(error.isForPerson, "\(folder)")
            }
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" }, "nothing reached the Mac")
        try await backend.trustAppTabFolder("/Users/me", tabID: "s11", macID: "m", homeConfirmed: true)
        try await backend.trustFolder("/Users/me/app", on: "m")
        #expect(seen.acpmuxCalls.filter { $0.0 == "acp.trust.set" }.compactMap { $0.1["cwd"] as? String }
                == ["/Users/me", "/Users/me/app"])
    }

    /// acpmux's own home rule (cmux#78002) refuses Trust Folder for the home folder itself from a
    /// phone unless `homeConfirmed: true` says the person chose it. The phone sends the person's
    /// choice whenever they made it ("Start in your home folder?" said yes), for whatever folder:
    /// the phone may not know a folder is the home folder (a link to it, review of #75803 at
    /// fe8c383a), and acpmux judges it. Never without that choice. An acpmux without the rule reads
    /// `cwd` and `level` only.
    @Test func theHomeFolderThePersonChoseCarriesTheirChoice() async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending")
        try await backend.trustAppTabFolder("/Users/me", tabID: "s11", macID: "m", homeConfirmed: true)
        try await backend.trustAppTabFolder("/Users/me/web", tabID: "s11", macID: "m", homeConfirmed: true)
        try await backend.trustAppTabFolder("/Users/me/web", tabID: "s11", macID: "m")
        try await backend.trustFolder("/Users/me/app", on: "m")
        let sets = seen.acpmuxCalls.filter { $0.0 == "acp.trust.set" }.map(\.1)
        #expect(sets.compactMap { $0["cwd"] as? String } == ["/Users/me", "/Users/me/web", "/Users/me/web", "/Users/me/app"])
        #expect(sets.map { $0["homeConfirmed"] as? Bool } == [true, true, nil, nil])
        #expect(sets.allSatisfy { $0["level"] as? String == "trusted" })
    }
}
