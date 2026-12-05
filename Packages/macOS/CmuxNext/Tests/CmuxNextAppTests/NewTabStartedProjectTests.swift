@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextTestSupport
import Foundation
import Testing

/// The New Tab default project is the project of the chat the person last picked and started (Leo
/// 2026-10-21: "we dont wanna have stuff constantly get clobbered by agents making projects ... your
/// recently PICKED AND STARTED CHAT... makes more sense"). A page's send tells the app
/// (`newTab.remember` `started`), which keeps it across launches for every later page's context;
/// nothing else writes it.
@MainActor
struct NewTabStartedProjectTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func remember(_ model: AgentPaneModel, _ params: [String: Any]) async -> [String: Any] {
        await model.respond(to: AgentPaneRequest(body: ["method": "newTab.remember", "params": params]))
    }

    @Test func aStartedProjectReachesTheNextLaunchsNewTabContext() async throws {
        let suite = "NewTabStartedProjectTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults, home: "/Users/you")
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        #expect(memory.startedProject == nil)
        let reply = await Self.remember(model, ["started": "/Users/you/src/atlas"])
        #expect(reply["ok"] as? Bool == true, "\(reply)")

        // Agent and model picks (any folder) leave it; a relative path is never one.
        _ = await Self.remember(model, ["agent": "claude", "model": "claude-opus-5-5", "folder": "/Users/you/briefs"])
        _ = await Self.remember(model, ["started": "briefs/2026-10-20-gui-push"])

        let relaunched = NewTabChoiceMemory(defaults: defaults, home: "/Users/you")
        #expect(relaunched.startedProject == "/Users/you/src/atlas")
        let page = AgentPaneNewTab(kind: .agent).startingIn(relaunched.startedProject)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
        #expect(json["startedProject"] as? String == "/Users/you/src/atlas")
    }

    /// A workspace an agent or the CLI makes in a folder never sends `started`: the default stays.
    @Test func aPageWithoutAStartNamesNoStartedProject() throws {
        let suite = "NewTabStartedProjectTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults, home: "/Users/you")
        memory.remember(AgentPaneRememberedPick(agent: "codex", model: "gpt-6-astra", folder: "/Users/you/Projects/lane"))
        #expect(memory.startedProject == nil)
        let json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(AgentPaneNewTab(kind: .agent).startingIn(memory.startedProject))) as? [String: Any]
        )
        #expect(json["startedProject"] == nil)
    }

    /// Cloud's last pick is its own (cmux#53226): a Cloud start tells the app (`cloudStarted`), which keeps it across
    /// launches apart from This Mac's started project, so a relaunched page with Cloud picked starts there.
    @Test func aCloudStartReachesTheNextLaunchsNewTabContextApartFromThisMacs() async throws {
        let suite = "NewTabStartedProjectTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults, home: "/Users/you")
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["started": "/Users/you/src/atlas"])
        let reply = await Self.remember(model, ["cloudStarted": "github:acme/api"])
        #expect(reply["ok"] as? Bool == true, "\(reply)")
        // Neither a bare name nor a relative path is a Cloud pick.
        _ = await Self.remember(model, ["cloudStarted": "acme/api"])
        _ = await Self.remember(model, ["cloudStarted": "briefs/lane"])

        let relaunched = NewTabChoiceMemory(defaults: defaults, home: "/Users/you")
        #expect(relaunched.cloudStartedProject == "github:acme/api")
        #expect(relaunched.startedProject == "/Users/you/src/atlas")
        let page = AgentPaneNewTab(kind: .agent).startingIn(relaunched.startedProject, cloud: relaunched.cloudStartedProject)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
        #expect(json["cloudStartedProject"] as? String == "github:acme/api")
        #expect(json["startedProject"] as? String == "/Users/you/src/atlas")

        // A Cloud start in a folder of this Mac replaces it; This Mac's stays.
        _ = await Self.remember(model, ["cloudStarted": "/Users/you/src/billing"])
        #expect(NewTabChoiceMemory(defaults: defaults, home: "/Users/you").cloudStartedProject == "/Users/you/src/billing")
        #expect(NewTabChoiceMemory(defaults: defaults, home: "/Users/you").startedProject == "/Users/you/src/atlas")

        // A chat page has no New Tab context: it asks (`newTab.cloudPick`) and gets the same pick; a chat on another
        // machine gets none.
        model.cloudPick = { NewTabChoiceMemory(defaults: defaults, home: "/Users/you").cloudStartedProject }
        let asked = await model.respond(to: AgentPaneRequest(body: ["method": "newTab.cloudPick"]))
        #expect((asked["value"] as? [String: Any])?["cloudStarted"] as? String == "/Users/you/src/billing", "\(asked)")
        model.remoteChat = true
        let remote = await model.respond(to: AgentPaneRequest(body: ["method": "newTab.cloudPick"]))
        #expect((remote["value"] as? [String: Any])?["cloudStarted"] == nil, "\(remote)")
    }

    /// A Cloud chat's page remembers its pick on this Mac, but its folders are the Cloud machine's (`/Users/cmux/…`):
    /// kept as this Mac's started project, the next New Agent Chat with Cloud named that path, the pane's check on this
    /// Mac refused it ("This folder no longer exists") while the composer showed No folder. Its agent pick still counts;
    /// a GitHub repository, which names no machine's disk, too.
    @Test func aPageOnAnotherMachineRemembersNoFolderOnThisMac() {
        var pick = AgentPaneRememberedPick(agent: "claude", model: "claude-opus-5-5", folder: "/Users/cmux/manaflow/manaflow/cmuxterm-hq")
        pick.started = "/Users/cmux/manaflow/manaflow/cmuxterm-hq"
        pick.cloudStarted = "/Users/cmux/manaflow/manaflow/cmuxterm-hq"
        let remote = pick.fromAnotherMachine
        #expect(remote.started == nil)
        #expect(remote.cloudStarted == nil)
        #expect(remote.folder == nil)
        #expect(remote.agent == "claude")
        #expect(remote.model == "claude-opus-5-5")
        pick.cloudStarted = "github:manaflow-ai/cmuxterm-hq"
        #expect(pick.fromAnotherMachine.cloudStarted == "github:manaflow-ai/cmuxterm-hq")
    }

    /// The pane decides, whatever host it sits in: a page whose chat is on another machine (`remoteChat`) sends its
    /// `started` folder as any page does, and this Mac keeps its agent but never that machine's path, even one that
    /// reads like this Mac's own home.
    @Test func aRemoteChatsPageRemembersItsAgentButNoFolder() async throws {
        let suite = "NewTabStartedProjectTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults, home: "/Users/you")
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        model.onRememberNewTab = { memory.remember($0) }
        _ = await Self.remember(model, ["started": "/Users/you/src/atlas"])
        model.remoteChat = true
        _ = await Self.remember(model, ["agent": "codex", "model": "gpt-6-astra", "started": "/Users/you/src/on-the-vm"])
        _ = await Self.remember(model, ["cloudStarted": "/Users/you/src/on-the-vm"])
        #expect(memory.startedProject == "/Users/you/src/atlas")
        #expect(memory.cloudStartedProject == nil)
        #expect(memory.agent == "codex")
    }

    /// A remote machine's folder an older build already kept here is never a start for this Mac, This Mac's or Cloud's:
    /// the person's own folders, and those outside any home, still are.
    @Test func aRememberedFolderInAnotherUsersHomeIsNoStartHere() throws {
        let suite = "NewTabStartedProjectTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = NewTabChoiceMemory(defaults: defaults, home: "/Users/austin")
        memory.remember({ var pick = AgentPaneRememberedPick(agent: ""); pick.started = "/Users/cmux/manaflow/manaflow/cmuxterm-hq"; pick.cloudStarted = "/home/cmux/src/api"; return pick }())
        #expect(memory.startedProject == nil)
        #expect(memory.cloudStartedProject == nil)
        memory.remember({ var pick = AgentPaneRememberedPick(agent: ""); pick.started = "/Users/austin/manaflow/cmuxterm-hq"; pick.cloudStarted = "/Volumes/work/api"; return pick }())
        #expect(memory.startedProject == "/Users/austin/manaflow/cmuxterm-hq")
        #expect(memory.cloudStartedProject == "/Volumes/work/api")
        #expect(AgentPaneRememberedPick.isThisMacsFolder("/Users/austin", home: "/Users/austin/"))
        #expect(!AgentPaneRememberedPick.isThisMacsFolder("/Users/austinwang/x", home: "/Users/austin"))
        #expect(AgentPaneRememberedPick.isThisMacsFolder("/private/tmp/x", home: "/Users/austin"))
    }

    /// A chat page on the page host (Chromium) reaches the request only through the page's op list.
    @Test func aChatPageCanAskForCloudsLastPick() {
        #expect(AgentPageOps.methods["newTab.cloudPick"] == "newTab.cloudPick")
    }
}
