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
    nonisolated static func acpmux(_ seen: NoFolderAgentStartTests.Seen, reason: String, decided: Bool = false,
                                   trustRefusal: String? = nil) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            seen.acpmux(method, params)
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[]}"#)]
            case "_acpmux/harnesses":
                return [reply(#"{"defaultHarness":"claude","harnesses":{"claude":{"argv":["claude-agent-acp"],"family":"claude"}}}"#)]
            case "session/new":
                let trusted = seen.acpmuxCalls.contains {
                    $0.0 == "acp.trust.set" && $0.1["cwd"] as? String == params["cwd"] as? String && $0.1["level"] as? String == "trusted"
                }
                if trusted { return [reply(#"{"sessionId":"sess-new"}"#)] }
                return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"Folder is not trusted","data":{"reason":"\#(reason)"}}}"#.utf8)]
            case "acp.trust.get":
                let cwd = params["cwd"] as? String ?? ""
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
                   trustRefusal: String? = nil) async throws -> (LiveWorkspaceCreationBackend, Workspace) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await NoFolderAgentStartTests.daemon(seen, answers: true).openChannel(service: "daemon", args: [:]),
                        macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen, reason: reason, decided: decided, trustRefusal: trustRefusal)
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

    /// Review of #75803 at bb223349 (blocker): a start refused in `/`, a folder above the Mac's home
    /// folder or the home folder itself carries no question, so one tap can't trust it through
    /// `acp.trust.set` (which checks no home rule); the refusal is plain and says what to do. A
    /// project folder still asks. The mock Mac's workspace has no terminal, so the phone knows none
    /// of its folders: a home folder is known by its path, and a project folder names its home.
    @Test(arguments: [
        ("/", false), ("/Users", false), ("/Users/", false), ("/users", false),
        ("/Users/me", false), ("/Users/me/", false), ("/Users/ME", false),
        ("/Users/me/app", true),
    ])
    func noQuestionForTheRootAboveTheHomeOrTheHomeItself(folder: String, asks: Bool) async throws {
        let seen = NoFolderAgentStartTests.Seen()
        let (backend, _) = try await connected(seen, reason: "trust.pending")
        do {
            _ = try await backend.startAgentSession(AgentChatStart(harness: "claude"), cwd: folder, macID: "m")
            Issue.record("a chat started in a folder the Mac refused")
        } catch let error as WorkspaceCreationError {
            #expect((error.trustAsk != nil) == asks, "\(folder): asks \(asks)")
            #expect(error.isForPerson)
            if !asks {
                #expect(!error.message.contains("when it asks"), "\(folder): never points at a question that won't come")
            }
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "acp.trust.set" })
    }

    /// The plain refusals' words: above the home folder the Mac's own; the home folder by name; a
    /// folder the phone can't place against any home (none of the Mac's folders it knows names one).
    @Test func theRefusalsWithNoQuestionSayWhatToDo() async throws {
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
        #expect(root?.message == "Chats can’t start in /. Choose another folder instead.")
        let above = await refusal("/Users")
        #expect(above?.message == AgentStartCopy.aboveHome("/Users"))
        let home = await refusal("/Users/me")
        #expect(home?.trustAsk == nil)
        #expect(home?.message == "Claude Code isn't trusted in your home folder, so it didn't start. Choose another folder, or trust your home folder on the Mac.")
        let unplaced = await refusal("/Volumes/Data/app")
        #expect(unplaced?.trustAsk == nil, "no folder the phone knows names the Mac's home: nothing is asked, never a guess")
        #expect(unplaced?.message == "Claude Code isn't trusted in app yet, so it didn't start. Choose another folder, or trust the folder on the Mac.")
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
    /// home folder whatever the Mac's folders the phone knows say. The most common home among them
    /// can be another one (a remote machine's `/home/ubuntu` tabs): the Mac's own home folder was
    /// then asked about, and Trust Folder went out for it without the person's choice. A `/./`
    /// part doesn't make the home folder another folder either.
    @Test func aHomeFolderIsNeverPlacedByTheFoldersThePhoneKnows() {
        typealias Backend = LiveWorkspaceCreationBackend
        let remote: Set<String> = ["/home/ubuntu/api", "/home/ubuntu/web"]
        #expect(Backend.trustPlace(of: "/Users/aziz", known: remote) == .home)
        #expect(Backend.trustPlace(of: "/Users/aziz/", known: remote) == .home)
        #expect(Backend.trustPlace(of: "/Users/./me", known: []) == .home)
        #expect(Backend.trustPlace(of: "/home/ubuntu", known: ["/Users/me/a", "/Users/me/b"]) == .home)
        #expect(Backend.trustPlace(of: "/Users/aziz/app", known: remote) == .other, "a folder in it is still asked about")
        #expect(Backend.trustPlace(of: "/Users/Shared", known: remote) == .other, "the shared folder is no one's home")
    }

    /// The rule itself, each case the review named: `/`, above the home folder, the home folder
    /// without and with the person's choice, and a project folder. A home folder is known by its
    /// own path; any other folder is asked about once one of the Mac's folders the phone knows (or
    /// the folder itself) names a home folder, and nothing is asked when none does.
    @Test func whichFoldersAreAskedAbout() {
        typealias Backend = LiveWorkspaceCreationBackend
        let known: Set<String> = ["/Users/me/web", "/Users/me/app", "/Users/me/docs", "/Users/other/x"]
        #expect(Backend.trustPlace(of: "/", known: known) == .aboveHome)
        #expect(Backend.trustPlace(of: "/Users", known: known) == .aboveHome)
        #expect(Backend.trustPlace(of: "/Users/me", known: known) == .home)
        #expect(Backend.trustPlace(of: "//Users/./me/", known: known) == .home)
        #expect(Backend.trustPlace(of: "/Users/me/app", known: known) == .other)
        #expect(Backend.trustPlace(of: "/Users/other", known: known) == .home, "a user's home folder, whoever's: never asked about")
        #expect(Backend.trustPlace(of: "/Volumes/Data/app", known: known) == .other)
        #expect(Backend.trustPlace(of: "/Volumes/Data/app", known: []) == .unknown)
        #expect(Backend.trustPlace(of: "/Users/me/../other", known: known) == .unknown)
        #expect(Backend.trustPlace(of: "relative/app", known: known) == .unknown)
        #expect(!Backend.asksTrust(.aboveHome, homeConfirmed: true))
        #expect(!Backend.asksTrust(.unknown, homeConfirmed: true))
        #expect(!Backend.asksTrust(.home, homeConfirmed: false), "the home folder without the person's choice")
        #expect(Backend.asksTrust(.home, homeConfirmed: true), "the home folder the person chose")
        #expect(Backend.asksTrust(.other, homeConfirmed: false), "a project folder")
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
    /// phone unless `homeConfirmed: true` says the person chose it. The phone sends it with the home
    /// folder the person chose, and only there: not without that choice, and never for another
    /// folder, even after "Start in your home folder?" said yes. An acpmux without the rule reads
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
        #expect(sets.map { $0["homeConfirmed"] as? Bool } == [true, nil, nil, nil])
        #expect(sets.allSatisfy { $0["level"] as? String == "trusted" })
    }
}
