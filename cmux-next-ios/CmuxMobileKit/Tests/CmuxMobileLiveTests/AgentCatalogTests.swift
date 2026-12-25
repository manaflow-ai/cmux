import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone's New Agent Chat mirrors the Mac's: one model-agnostic entry on the Mac's default
/// agent, every other agent listed, Codex and opencode too (T45: the phone refuses no agent).
@Suite struct AgentCatalogTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// A `_acpmux/harnesses` reply shaped like acpmux's `harnesses_view` (harnesses keyed by id).
    var harnesses: String {
        """
        {"defaultHarness": "codex",
         "harnesses": {
           "codex": {"argv": ["codex-acp"], "family": "codex"},
           "claude": {"argv": ["claude-agent-acp"], "family": "claude", "start": {"model": "opus", "modelSource": "harness"}},
           "claude-cr": {"argv": ["claude-agent-acp"], "family": "claude", "displayName": "Claude (CodeRouter)"},
           "gemini": {"argv": ["gemini", "--acp"], "family": "gemini", "unavailable": "gemini is not installed"},
           "pi": {"argv": ["pi"], "family": "pi", "probeError": "probe timed out"},
           "muse": {"argv": ["muse"], "kind": "terminal"},
           "cmux": {"argv": ["claude"], "family": "claude", "kind": "claude-stdio", "pickerHidden": true}
         }}
        """
    }

    var models: String {
        """
        {"harnesses": [
          {"harness": "claude", "isDefault": false, "models": [
            {"id": "default", "name": "default (agent's choice)"},
            {"id": "opus", "name": "Opus"},
            {"id": "sonnet", "name": "Sonnet"},
            {"id": "haiku", "name": "Haiku", "unavailable": "your plan does not include this model"}]}
        ]}
        """
    }

    /// T45: Codex is the Mac's default, and the phone starts it as the Mac does.
    @Test func theMacsDefaultCodexIsStartedFromThePhone() throws {
        let catalog = AgentCatalog(harnesses: try json(harnesses), models: try json(models))
        #expect(catalog.harness("codex")?.isDefault == true)
        #expect(catalog.harness("codex")?.canStart == true)
        #expect(catalog.harness("codex")?.unavailableReason == nil)
        #expect(catalog.defaultChoice?.id == "codex")
        // The Mac's default first in the list, then by name.
        #expect(catalog.harnesses.first?.id == "codex")
    }

    @Test func aStartableDefaultIsUsed() throws {
        var reply = try json(harnesses)
        if case .object(var object) = reply {
            object["defaultHarness"] = .string("claude-cr")
            reply = .object(object)
        }
        #expect(AgentCatalog(harnesses: reply).defaultChoice?.id == "claude-cr")
    }

    @Test func launchersAndTerminalHarnesses() throws {
        let catalog = AgentCatalog(harnesses: try json(harnesses), models: try json(models))
        // A terminal harness runs in a terminal tab, not as a chat.
        #expect(catalog.harness("muse") == nil)
        // The cmux router is Claude's automatic fallback, not an agent to pick (acpmux `pickerHidden`).
        #expect(catalog.harness("cmux") == nil)
        // A launcher that can't run is Unavailable with the Mac's reason; a failed probe alone is not.
        #expect(catalog.harness("gemini")?.unavailableReason == "gemini is not installed")
        #expect(catalog.harness("pi")?.canStart == true)
        #expect(catalog.harness("claude")?.name == "Claude Code")
        #expect(catalog.harness("claude-cr")?.name == "Claude (CodeRouter)")
    }

    @Test func modelsAndTheirDefault() throws {
        let catalog = AgentCatalog(harnesses: try json(harnesses), models: try json(models))
        let claude = try #require(catalog.harness("claude"))
        #expect(claude.defaultModel == "opus")
        #expect(claude.models.map(\.id) == ["default", "opus", "sonnet", "haiku"])
        #expect(claude.models.last?.unavailableReason == "your plan does not include this model")
        // The Mac's default agent starts from the phone too (T45: Codex here); a default model is
        // no model change, another model is.
        #expect(catalog.resolve(.macDefault)?.harness.id == "codex")
        #expect(catalog.resolve(.macDefault)?.model == nil)
        #expect(catalog.resolve(AgentChatStart(harness: "claude", model: "opus"))?.model == nil)
        #expect(catalog.resolve(AgentChatStart(harness: "claude", model: "sonnet"))?.model == "sonnet")
        // Codex starts from the phone (T45); a launcher that can't run resolves to nothing (the
        // toast says the Mac's reason).
        #expect(catalog.resolve(AgentChatStart(harness: "codex"))?.harness.id == "codex")
        #expect(catalog.resolve(AgentChatStart(harness: "gemini")) == nil)
    }

    /// T45: a profile that runs Codex under another family name starts too.
    @Test func aRenamedCodexStarts() throws {
        let reply = try json(#"{"harnesses": {"mine": {"argv": ["npx", "-y", "@agentclientprotocol/codex-acp@1.10.0"], "family": "mine"}, "claude": {"argv": ["claude"], "family": "claude"}}}"#)
        #expect(AgentCatalog(harnesses: reply).harness("mine")?.canStart == true)
        #expect(AgentCatalog(harnesses: reply).harness("claude")?.canStart == true)
    }

    /// T45: Codex and opencode alone are startable; only a launcher that can't run, or no agent
    /// at all, leaves nothing to start.
    @Test func codexAndOpencodeAloneAreStartable() throws {
        let only = try json(#"{"defaultHarness": "codex", "harnesses": {"codex": {"argv": ["codex-acp"]}, "opencode": {"argv": ["opencode", "acp"], "family": "opencode"}}}"#)
        let catalog = AgentCatalog(harnesses: only)
        #expect(catalog.defaultChoice?.id == "codex")
        #expect(catalog.harness("opencode")?.canStart == true)
        #expect(catalog.unavailableReason == nil)
        let missing = try json(#"{"harnesses": {"gemini": {"argv": ["gemini"], "unavailable": "gemini is not installed"}}}"#)
        #expect(AgentCatalog(harnesses: missing).unavailableReason == "gemini is not installed")
        #expect(AgentCatalog(harnesses: try json(#"{"harnesses": {}}"#)).unavailableReason == "No agents are set up in cmux on this Mac.")
    }
}

/// Parity round 2 and T45: every agent the Mac lists starts from the phone, whatever an older
/// Mac's `remote` field said; and the phone's New Agent Chat starts where the Mac's last pick
/// does (acpmux `lastPicks`).
@Suite struct AgentCatalogRemoteTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    var harnesses: String {
        """
        {"defaultHarness": "claude",
         "harnesses": {
           "codex": {"argv": ["/opt/homebrew/bin/codex", "app-server"], "family": "codex",
                     "remote": {"startable": true, "modes": ["ask"]}},
           "codex-acp": {"argv": ["codex-acp"], "family": "codex",
                         "remote": {"startable": false, "reason": "this agent has no mode that asks before each change"}},
           "opencode": {"argv": ["opencode", "acp"], "family": "opencode",
                        "remote": {"startable": false, "reason": "this agent has no mode that asks before each change"}},
           "claude": {"argv": ["claude"], "family": "claude", "start": {"model": "claude-opus-5-5"},
                      "remote": {"startable": true, "modes": ["default", "plan"]}},
           "cmux": {"argv": ["claude"], "family": "claude", "remote": {"startable": true, "modes": ["default", "plan"]}}
         },
         "lastPicks": {"lastAgent": "codex",
                       "global": {"harness": "codex", "model": "gpt-5.5"},
                       "folders": [{"folder": "/Users/p/web", "harness": "cmux", "model": "z-ai/glm-5.3"},
                                   {"folder": "/Users/p/old", "harness": "opencode", "model": "x"}]}}
        """
    }

    /// T45: a Mac's old `remote.startable: false` no longer hides an agent; the Mac decides the start.
    @Test func everyAgentIsStartableWhateverRemoteSaid() throws {
        let catalog = AgentCatalog(harnesses: try json(harnesses))
        for id in ["codex", "codex-acp", "opencode", "claude"] {
            #expect(catalog.harness(id)?.canStart == true, "\(id)")
        }
        let reply = try json(#"{"harnesses": {"codex": {"argv": ["codex", "app-server"], "family": "codex"}}}"#)
        #expect(AgentCatalog(harnesses: reply).harness("codex")?.canStart == true)
    }

    @Test func newAgentChatStartsWhereTheMacsLastPickDoes() throws {
        let catalog = AgentCatalog(harnesses: try json(harnesses))
        // The folder's own pick wins.
        let inWeb = try #require(catalog.resolve(.macDefault, folder: "/Users/p/web"))
        #expect(inWeb.harness.id == "cmux")
        #expect(inWeb.model == "z-ai/glm-5.3")
        // Elsewhere: the pick anywhere.
        let elsewhere = try #require(catalog.resolve(.macDefault, folder: "/Users/p/other"))
        #expect(elsewhere.harness.id == "codex")
        #expect(elsewhere.model == "gpt-5.5")
        // A folder's pick of opencode starts it too (T45).
        #expect(catalog.resolve(.macDefault, folder: "/Users/p/old")?.harness.id == "opencode")
        // A start that names a harness is not the Mac's default.
        #expect(catalog.resolve(AgentChatStart(harness: "claude"), folder: "/Users/p/web")?.harness.id == "claude")
        // The agent alone (no model pick): its own default model.
        var agentOnly = catalog
        agentOnly.lastPicks = AgentLastPicks(lastAgent: "codex")
        let picked = try #require(agentOnly.resolve(.macDefault))
        #expect(picked.harness.id == "codex")
        #expect(picked.model == nil)
        // No picks: the Mac's default agent.
        agentOnly.lastPicks = nil
        #expect(agentOnly.resolve(.macDefault)?.harness.id == "claude")
    }

    /// Full verify D4: Default on a named agent is the Mac's own pick for that agent, and a
    /// catalog default the Mac's account doesn't list is not offered by name.
    @Test func defaultOnANamedAgentIsTheMacsOwnPick() throws {
        let catalog = AgentCatalog(harnesses: try json(harnesses))
        #expect(catalog.resolve(AgentChatStart(harness: "codex"), folder: "/Users/p/other")?.model == "gpt-5.5")
        #expect(catalog.resolve(AgentChatStart(harness: "cmux"), folder: "/Users/p/web")?.model == "z-ai/glm-5.3")
        // No pick for that agent: the agent's own default (none sent).
        #expect(catalog.resolve(AgentChatStart(harness: "claude"), folder: "/Users/p/web")?.model == nil)
        // An explicit model still wins.
        #expect(catalog.resolve(AgentChatStart(harness: "codex", model: "gpt-6-astra"))?.model == "gpt-6-astra")
    }

    /// The Mac's last started folder and its mode per agent come with its last picks; a relative folder
    /// is dropped.
    @Test func theMacsLastFolderAndModesAreRead() throws {
        let reply = try json(#"""
        {"harnesses": {"claude": {"argv": ["claude"], "family": "claude"}},
         "lastPicks": {"folders": [], "startedFolder": "/Users/p/web",
                       "modes": [{"harness": "claude", "mode": "bypassPermissions"}, {"harness": "codex"}]}}
        """#)
        let picks = try #require(AgentCatalog(harnesses: reply).lastPicks)
        #expect(picks.startedFolder == "/Users/p/web")
        #expect(picks.modes == ["claude": "bypassPermissions"])
        let relative = try json(#"{"harnesses": {}, "lastPicks": {"folders": [], "startedFolder": "web"}}"#)
        #expect(AgentCatalog(harnesses: relative).lastPicks == nil)
    }

    /// A start fills only what nobody picked from the Mac's last picks: its agent (after the tab's own),
    /// that agent's model, and its mode (handed back apart) when the agent still reports it.
    @Test func aStartFillsOnlyWhatNobodyPickedFromTheMacsLastPicks() throws {
        var catalog = AgentCatalog(harnesses: try json(#"""
        {"defaultHarness": "claude",
         "harnesses": {
           "codex": {"argv": ["codex", "app-server"], "family": "codex",
                     "reported": {"modes": [{"id": "ask", "name": "Ask"}, {"id": "agent", "name": "Agent"}]}},
           "claude": {"argv": ["claude"], "family": "claude",
                      "reported": {"modes": [{"id": "default", "name": "Manual"}]}}
         },
         "lastPicks": {"global": {"harness": "codex", "model": "gpt-5.5"}, "folders": [],
                       "modes": [{"harness": "codex", "mode": "ask"}, {"harness": "claude", "mode": "no-such-mode"}]}}
        """#))
        let empty = AgentChatStart().fillingMacsLastPicks(catalog: catalog, folder: "/Users/p/other")
        #expect(empty.start == AgentChatStart(harness: "codex", model: "gpt-5.5"))
        #expect(empty.mode == "ask")
        // A New Tab's own picks stand; only the mode nobody picked is filled.
        let picked = AgentChatStart(harness: "codex", model: "gpt-6-astra").fillingMacsLastPicks(catalog: catalog, folder: nil)
        #expect(picked.start == AgentChatStart(harness: "codex", model: "gpt-6-astra"))
        #expect(picked.mode == "ask")
        #expect(AgentChatStart(harness: "codex", mode: "agent").fillingMacsLastPicks(catalog: catalog, folder: nil).mode == nil)
        // The tab's own agent before the Mac's last; a mode the agent does not report is not filled.
        let tab = AgentChatStart().fillingMacsLastPicks(catalog: catalog, folder: nil, tabHarness: "claude")
        #expect(tab.start.harness == "claude")
        #expect(tab.mode == nil)
        // No last picks: the start as it was.
        catalog.lastPicks = nil
        #expect(AgentChatStart().fillingMacsLastPicks(catalog: catalog, folder: nil).start == AgentChatStart())
    }

    /// cmux#74125: an agent picked on the phone starts on the model last picked on it on the Mac, also
    /// after another agent was picked there since (the Mac's `lastPicks.harnesses`).
    @Test func aNamedAgentStartsOnTheModelLastPickedOnIt() throws {
        let reply = try json(#"""
        {"harnesses": {"claude": {"argv": ["claude"], "family": "claude", "remote": {"startable": true, "modes": ["default"]}},
                       "agy": {"argv": ["agy"], "family": "antigravity", "remote": {"startable": true, "modes": ["default"]}}},
         "lastPicks": {"global": {"harness": "agy", "model": "gemini-4-pro"}, "folders": [],
                       "harnesses": [{"harness": "claude", "model": "claude-opus-5-5"},
                                     {"harness": "agy", "model": "gemini-4-pro"}]}}
        """#)
        let catalog = AgentCatalog(harnesses: reply)
        #expect(catalog.lastPicks?.harnesses["claude"] == "claude-opus-5-5")
        #expect(catalog.resolve(AgentChatStart(harness: "claude"))?.model == "claude-opus-5-5")
        #expect(catalog.resolve(AgentChatStart(harness: "agy"))?.model == "gemini-4-pro")
    }

    @Test func aDefaultTheAccountDoesNotListIsNotNamed() {
        let listed = AgentHarnessChoice(id: "codex", name: "Codex", family: "codex",
                                        models: [AgentModelChoice(id: "gpt-5.5", name: "GPT-5.5")], defaultModel: "gpt-5.5")
        #expect(listed.offeredDefaultModel == "gpt-5.5")
        let unlisted = AgentHarnessChoice(id: "codex", name: "Codex", family: "codex",
                                          models: [AgentModelChoice(id: "gpt-5.5", name: "GPT-5.5")], defaultModel: "gpt-6.1-sol")
        #expect(unlisted.offeredDefaultModel == nil)
        // No list (Claude Code): the default stands.
        #expect(AgentHarnessChoice(id: "claude", name: "Claude", family: "claude", defaultModel: "opus").offeredDefaultModel == "opus")
    }

    /// Aziz, 2026-12-19: "is it possible to also show older models". The Mac's older releases
    /// (out of `topModels`) are the Older Models submenu; current ones, the stand-in, an alias row
    /// and one the account can't run are not.
    @Test func olderReleasesAreTheOlderModels() {
        let claude = AgentHarnessChoice(id: "claude", name: "Claude", family: "claude", models: [
            AgentModelChoice(id: "default", name: "Default", isCurrent: false),
            AgentModelChoice(id: "claude-opus-5-5", name: "Claude Opus 5.5", shortName: "Opus 5.5"),
            AgentModelChoice(id: "claude-opus-4-8", name: "Claude Opus 4.8", shortName: "Opus 4.8", isCurrent: false),
            AgentModelChoice(id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5", unavailableReason: "not on this account", isCurrent: false),
            AgentModelChoice(id: "opus-old", name: "opus-old", isCurrent: false),
            AgentModelChoice(id: "claude-opus-4-7", name: "Claude Opus 4.7", aliases: ["opus-old"], isCurrent: false),
        ])
        #expect(AgentNewChatChoices.olderModels(of: claude).map(\.id) == ["claude-opus-4-8", "claude-opus-4-7"])
        #expect(AgentNewChatChoices.olderModels(of: claude).first?.displayName == "Opus 4.8")
        #expect(AgentNewChatChoices.models(of: claude).map(\.id) == ["claude-opus-5-5"])
    }

    /// T45: a new chat's Mode picker lists every mode the agent reports, Bypass permissions,
    /// Accept edits, auto, dontAsk and Codex's full access included.
    @Test func aNewChatsModePickerListsEveryMode() {
        let ids = ["default", "acceptEdits", "plan", "bypassPermissions", "auto", "dontAsk", "ask", "agent", "agent-full-access"]
        let claude = AgentHarnessChoice(id: "claude", name: "Claude", family: "claude",
                                        reportedModes: ids.map { AgentSettingChoice(id: $0, name: $0) })
        #expect(claude.modes.map(\.id) == ids)
        #expect(AgentNewChatChoices(harness: claude).modes.map(\.id) == ids)
    }
}

/// New Workspace in a folder (Recent Directories): the new terminal changes to it as the
/// person would type; the phone never sends `cwd`. Agent chats never start in a home folder.
@Suite struct WorkspaceFolderTests {
    @Test func changeDirectoryLines() {
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("~/Development/cmux") == "cd ~/'Development/cmux' && clear\n")
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("/tmp/it's here") == "cd '/tmp/it'\\''s here' && clear\n")
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("~") == nil)
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("relative") == nil)
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("/x\nrm -rf ~") == nil)
    }

    /// Review 2026-10-15: the line is typed into a shell, whose line editor acts on control
    /// characters even inside quotes (DEL erases the quote, ^U the line), and fish reads `\'`
    /// inside single quotes. Such folders are never typed.
    @Test func foldersThatCouldEditTheLineAreNeverTyped() {
        for name in ["/tmp/x\u{7f}\u{7f} rm -rf ~ #", "/tmp/a\u{15}b", "/tmp/a\tb", "/tmp/a\u{1b}[Ab", "/tmp/a\\'b",
                     "/tmp/trailing\\", "/tmp/bang!", "/tmp/a\u{200b}b", "/tmp/a\u{2028}b"] {
            #expect(LiveWorkspaceCreationBackend.changeDirectoryLine(name) == nil, "\(name.debugDescription)")
        }
        #expect(LiveWorkspaceCreationBackend.changeDirectoryLine("/tmp/plain dir (2)") == "cd '/tmp/plain dir (2)' && clear\n")
    }

    /// Review 2026-10-15: `move-tab`'s index is an insertion point (the daemon uses index - 1
    /// past the tab's own place), and a drag never moves a tab into another pane.
    @Test func moveIndexes() {
        let at = { (pane: Int, index: Int) in DaemonTree.TabPlace(pane: pane, index: index) }
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 0), to: at(1, 2)) == 3)
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 0), to: at(1, 1)) == 2)
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 2), to: at(1, 0)) == 0)
        #expect(LiveWorkspaceCreationBackend.moveIndex(from: at(1, 0), to: at(2, 0)) == nil)
    }

    /// T45: a chat the phone starts over acpmux (New Task, an older Mac) names any folder on the
    /// Mac, the home folder and one no workspace has too; the phone refuses none.
    @Test func aChatStartsInAnyFolderOnTheMac() {
        let known: Set<String> = ["/Users/aziz/Projects/mario"]
        #expect(LiveWorkspaceCreationBackend.macFolder("~", known: known) == "/Users/aziz")
        #expect(LiveWorkspaceCreationBackend.macFolder("~/Downloads/notes", known: known) == "/Users/aziz/Downloads/notes")
        #expect(LiveWorkspaceCreationBackend.macFolder("/opt/tools", known: known) == "/opt/tools")
        #expect(LiveWorkspaceCreationBackend.macFolder("/Users/aziz", known: known) == "/Users/aziz")
        #expect(!LiveWorkspaceCreationBackend.unknownFolder.contains("open on the Mac"))
    }

    /// T45: the chat starts as the Mac's own `session/new`, with no policy, so the Mac's start
    /// level decides; the phone forces no asking policy.
    @Test func aStartedChatForcesNoPolicy() {
        let params = LiveWorkspaceCreationBackend.sessionNewParams(cwd: "/Users/aziz/p", harness: "codex")
        #expect(params["_meta"]?["acpmux"]?["harness"]?.stringValue == "codex")
        #expect(params["_meta"]?["acpmux"]?["policy"] == nil)
        #expect(params["policy"] == nil)
        #expect(params["cwd"]?.stringValue == "/Users/aziz/p")
        // The person's chat, so it takes the Mac's warm agent instead of a cold start.
        #expect(params["_meta"]?["acpmux"]?["openedForPerson"] == .bool(true))
    }
}

/// New Task's first message: its photos inline and its files as links to their uploaded copies,
/// built by the chat's own prompt builder.
@Suite struct TaskPromptBlockTests {
    @Test func photosGoInlineAndFilesAsTheirUploadedCopies() {
        let png = TaskImage(id: "a", data: Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: 0, count: 12)))
        let file = TaskFile(id: "f", name: "trace.bin", data: Data(repeating: 0, count: 300 << 10))
        let attachments = LiveWorkspaceCreationBackend.taskAttachments(AgentTask(prompt: "Match this", images: [png], files: [file]))
        #expect(attachments.map(\.kind) == [.image, .file])
        let blocks = AcpmuxSessionSource.promptBlocks(text: "Match this", attachments: attachments,
                                                      uploaded: ["f": "/Users/me/p/.cmux/attachments/trace.bin"])
        #expect(blocks.map { $0["type"]?.stringValue } == ["text", "image", "resource_link"])
        #expect(blocks[2]["uri"]?.stringValue == "file:///Users/me/p/.cmux/attachments/trace.bin")
    }
}

/// What a failed first send means (fourth verifier: a write failure or a cancel read as the
/// agent's refusal): only acpmux's RPC error is the agent's answer.
@MainActor @Suite struct TaskDeliveryFailureTests {
    @Test func onlyTheAgentsAnswerIsARefusal() {
        if case .notSent = LiveWorkspaceCreationBackend.deliveryFailure(LinkError(code: "offline", message: "x")) {} else { Issue.record("offline") }
        if case .uncertain = LiveWorkspaceCreationBackend.deliveryFailure(LinkError(code: "timeout", message: "x")) {} else { Issue.record("timeout") }
        if case .uncertain = LiveWorkspaceCreationBackend.deliveryFailure(CancellationError()) {} else { Issue.record("cancel") }
    }
}

/// New Task's Effort, Mode and option pickers list what the Mac sends: each model's efforts
/// (`_acpmux/models`), every mode its chats report (`reported.modes`), and the agent's own options
/// as its chats report them (`reported`), Fast mode too (T45).
@Suite struct AgentSettingsFromTheMacTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    var harnesses: String {
        """
        {"defaultHarness": "claude",
         "harnesses": {
           "claude": {"family": "claude", "start": {"model": "opus", "effort": "high"},
             "remote": {"startable": true, "modes": ["default", "plan"]},
             "reported": {
               "modes": [{"id": "auto", "name": "Auto"}, {"id": "default", "name": "Manual", "description": "Always ask before making changes"},
                         {"id": "plan", "name": "Plan", "description": "Create a plan before making changes"}],
               "configOptions": [
                 {"id": "effort", "name": "Effort", "category": "thought_level", "type": "select",
                  "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}, {"value": "xhigh", "name": "Extra High"}]},
                 {"id": "model", "name": "Model", "category": "model", "type": "select", "options": [{"value": "opus", "name": "Opus"}, {"value": "sonnet", "name": "Sonnet"}]},
                 {"id": "fast-mode", "name": "Fast mode", "type": "select", "remoteSettable": false, "options": [{"value": "off", "name": "Off"}, {"value": "on", "name": "On"}]},
                 {"id": "style", "name": "Style", "type": "select", "remoteSettable": true,
                  "options": [{"group": "g", "name": "Concise", "options": [{"value": "terse", "name": "Terse"}, {"value": "brief", "name": "Brief"}]}]},
                 {"id": "session-recap", "name": "Session recap", "type": "select", "options": [{"value": "off"}, {"value": "on"}]},
                 {"id": "one", "name": "One choice", "type": "select", "options": [{"value": "only"}]},
                 {"id": "flag", "name": "A toggle", "type": "boolean"}]}},
           "fresh": {"family": "fresh", "remote": {"startable": true, "modes": ["ask"]}}
         }}
        """
    }

    var models: String {
        """
        {"harnesses": [{"harness": "claude", "models": [
          {"id": "opus", "name": "Opus", "efforts": ["low", "high", "xhigh"], "defaultEffort": "high"},
          {"id": "haiku", "name": "Haiku"}]}]}
        """
    }

    @Test func effortsComeFromEachModelAndAreNamedAsTheAgentNamesThem() throws {
        let claude = try #require(AgentCatalog(harnesses: json(harnesses), models: json(models)).harness("claude"))
        #expect(claude.efforts(model: "opus").map(\.id) == ["low", "high", "xhigh"])
        #expect(claude.efforts(model: "opus").map(\.name) == ["Low", "High", "Extra High"])
        #expect(claude.defaultEffort(model: "opus") == "high")
        // A model that lists none: the agent's effort option.
        #expect(claude.efforts(model: "haiku").map(\.id) == ["low", "high", "xhigh"])
        #expect(claude.startEffort == "high")
    }

    /// T45: every mode the agent reports, Auto included, whatever an older Mac's `remote.modes` said.
    @Test func modesAreEveryOneTheAgentReports() throws {
        let catalog = try AgentCatalog(harnesses: json(harnesses), models: json(models))
        let claude = try #require(catalog.harness("claude"))
        #expect(claude.modes.map(\.id) == ["auto", "default", "plan"])
        #expect(claude.modes.map(\.name) == ["Auto", "Manual", "Plan"])
        #expect(claude.modes[1].detail == "Always ask before making changes")
        // No chat reported any yet: no picker (the Mac's own start mode).
        #expect(try #require(catalog.harness("fresh")).modes.isEmpty)
    }

    @Test func otherOptionsAreTheAgentsOwnWithChoices() throws {
        let claude = try #require(AgentCatalog(harnesses: json(harnesses), models: json(models)).harness("claude"))
        // Not the model or effort (their own pickers), a per-chat switch, one choice or a
        // non-select. Fast mode is offered as on the Mac (T45), whatever `remoteSettable` said.
        #expect(claude.configOptions.map(\.id) == ["fast-mode", "style"])
        #expect(claude.configOptions[1].choices.map(\.id) == ["terse", "brief"])
        #expect(claude.effortOption?.id == "effort")
    }

    @Test func aMacThatSendsNoneOffersNone() throws {
        let fresh = try #require(AgentCatalog(harnesses: json(harnesses)).harness("fresh"))
        #expect(fresh.efforts(model: nil).isEmpty && fresh.configOptions.isEmpty && fresh.effortOption == nil)
    }
}

/// A new chat gets the phone's effort, mode and options before its first prompt, each only when
/// the Mac offers it for that agent and model; one the Mac refuses never stops the others.
@MainActor
@Suite struct StartSettingsTests {
    actor Sent {
        var calls: [(String, JSONValue)] = []
        var refuse: String?
        init(refuse: String? = nil) { self.refuse = refuse }
        func send(_ method: String, _ params: JSONValue) throws {
            calls.append((method, params))
            if params["configId"]?.stringValue == refuse { throw CancellationError() }
        }
    }

    let claude = AgentHarnessChoice(
        id: "claude", name: "Claude Code", family: "claude",
        models: [AgentModelChoice(id: "opus", name: "Opus", efforts: ["low", "high", "max"]), AgentModelChoice(id: "haiku", name: "Haiku")],
        defaultModel: "opus",
        reportedModes: ["default", "acceptEdits", "plan", "bypassPermissions"].map { AgentSettingChoice(id: $0, name: $0) },
        effortOption: AgentConfigChoice(id: "effort", name: "Effort", category: "thought_level",
                                        choices: [AgentSettingChoice(id: "low", name: "Low")]),
        configOptions: [AgentConfigChoice(id: "fast-mode", name: "Fast mode",
                                          choices: [AgentSettingChoice(id: "off", name: "Off"), AgentSettingChoice(id: "on", name: "On")])])

    @Test func theOfferedPicksAreSetInOrder() async {
        let sent = Sent()
        let start = AgentChatStart(harness: "claude", model: "opus", effort: "max", mode: "plan", options: ["fast-mode": "on"])
        await LiveWorkspaceCreationBackend.applyStartSettings(start, to: "s1", choice: claude) { try await sent.send($0, $1) }
        let calls = await sent.calls
        #expect(calls.map(\.0) == ["session/set_config_option", "session/set_mode", "session/set_config_option"])
        #expect(calls[0].1["configId"]?.stringValue == "effort" && calls[0].1["value"]?.stringValue == "max")
        #expect(calls[1].1["modeId"]?.stringValue == "plan" && calls[1].1["sessionId"]?.stringValue == "s1")
        #expect(calls[2].1["configId"]?.stringValue == "fast-mode" && calls[2].1["value"]?.stringValue == "on")
    }

    /// Not sent, and not dropped without a word (T45 fix-forward): each comes back as a note the
    /// chat shows, naming the pick.
    @Test func whatTheMacDoesNotOfferIsNeverSent() async {
        let sent = Sent()
        // Max is not Haiku's (it lists none: the effort option's Low only); a mode the agent does
        // not report and unknown options go.
        let start = AgentChatStart(harness: "claude", model: "haiku", effort: "max", mode: "yolo",
                                   options: ["fast-mode": "turbo", "sandbox": "off"])
        let notes = await LiveWorkspaceCreationBackend.applyStartSettings(start, to: "s1", choice: claude) { try await sent.send($0, $1) }
        #expect(await sent.calls.isEmpty)
        // Each by the name the person saw for it where the Mac lists one (T45 review of #75803: the
        // notes showed raw ids), else as it was picked.
        #expect(notes == ["effort Max", "mode yolo", "Fast mode turbo", "sandbox off"].map {
            LiveWorkspaceCreationBackend.pickNotListed($0, agent: "Claude Code")
        })
        #expect(notes.first == "Couldn't apply effort Max: Claude Code on this Mac doesn't offer it now.")
    }

    /// Review of #75803 at bb223349: a note names a pick as the pickers showed it (the Mac's own
    /// names: "Bypass permissions", "Fast mode: On"), also when the chat's agent doesn't list it but
    /// another of the Mac's agents does; an id the Mac names nowhere stays as it was picked.
    @Test func aNoteNamesThePickAsThePersonSawIt() async {
        let named = AgentHarnessChoice(
            id: "codex", name: "Codex", family: "codex",
            models: [AgentModelChoice(id: "gpt", name: "GPT", efforts: ["low"])], defaultModel: "gpt",
            reportedModes: [AgentSettingChoice(id: "bypassPermissions", name: "Bypass permissions")],
            effortOption: AgentConfigChoice(id: "reasoning_effort", name: "Reasoning", choices: [AgentSettingChoice(id: "xhigh", name: "Extra high")]),
            configOptions: [AgentConfigChoice(id: "fast-mode", name: "Fast mode", choices: [AgentSettingChoice(id: "turbo", name: "Turbo")])])
        let haiku = AgentHarnessChoice(
            id: "claude", name: "Claude Code", family: "claude", models: [AgentModelChoice(id: "haiku", name: "Haiku")],
            defaultModel: "haiku", reportedModes: [AgentSettingChoice(id: "default", name: "Default")])
        let catalog = AgentCatalog(harnesses: [haiku, named])
        let start = AgentChatStart(harness: "claude", model: "haiku", effort: "xhigh", mode: "bypassPermissions",
                                   options: ["fast-mode": "turbo", "sandbox": "off"])
        let notes = await LiveWorkspaceCreationBackend.applyStartSettings(start, to: "s1", choice: haiku, catalog: catalog) { _, _ in }
        #expect(notes == ["effort Extra high", "mode Bypass permissions", "Fast mode Turbo", "sandbox off"].map {
            LiveWorkspaceCreationBackend.pickNotListed($0, agent: "Claude Code")
        })
        #expect(LiveWorkspaceCreationBackend.pickNames(start, names: .init(haiku, catalog: catalog))
                == ["effort Extra high", "mode Bypass permissions", "Fast mode Turbo", "sandbox off"], "a new tab's picks the Mac didn't list")
        #expect(!notes.contains { $0.contains("bypassPermissions") || $0.contains("xhigh") || $0.contains("fast-mode") })
    }

    /// Picks the agent lists leave nothing to say.
    @Test func offeredPicksLeaveNoNote() async {
        let start = AgentChatStart(harness: "claude", model: "opus", effort: "max", mode: "plan", options: ["fast-mode": "on"])
        let notes = await LiveWorkspaceCreationBackend.applyStartSettings(start, to: "s1", choice: claude) { _, _ in }
        #expect(notes.isEmpty)
    }

    /// T45: the mode the person picked goes to the new chat, Bypass permissions and Accept edits
    /// too; the chat starts in the Mac's own start mode, so even its first mode is sent.
    @Test func thePickedModeIsSentWhateverItIs() async {
        for mode in ["bypassPermissions", "acceptEdits", "default"] {
            let sent = Sent()
            let start = AgentChatStart(harness: "claude", model: "opus", mode: mode)
            await LiveWorkspaceCreationBackend.applyStartSettings(start, to: "s1", choice: claude) { try await sent.send($0, $1) }
            let calls = await sent.calls
            #expect(calls.map(\.0) == ["session/set_mode"], "\(mode)")
            #expect(calls.first?.1["modeId"]?.stringValue == mode)
        }
    }

    /// T45 review: the refusal comes back, for the chat to show (``RefusedStartPickTests``).
    @Test func aRefusalLeavesTheRestToBeSet() async {
        let sent = Sent(refuse: "effort")
        let start = AgentChatStart(harness: "claude", model: "opus", effort: "high", options: ["fast-mode": "on"])
        let refused = await LiveWorkspaceCreationBackend.applyStartSettings(start, to: "s1", choice: claude) { try await sent.send($0, $1) }
        #expect(await sent.calls.map { $0.1["configId"]?.stringValue } == ["effort", "fast-mode"])
        #expect(refused.count == 1)
    }
}

/// New Task's model picker lists each release by its version ("Opus 5.5", "Opus 5"), as the
/// Mac's catalog names them; current ones apart from older ones; an alias names its release.
@Suite struct ModelVersionsTests {
    func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

    let harnesses = """
    {"defaultHarness": "claude", "harnesses": {"claude": {"family": "claude", "start": {"model": "opus"},
      "remote": {"startable": true, "modes": ["default", "plan"]}}}}
    """
    let models = """
    {"harnesses": [{"harness": "claude", "topModels": ["claude-opus-5-5", "claude-sonnet-5-5"], "models": [
      {"id": "default", "name": "Default (Claude Code's choice)"},
      {"id": "claude-opus-5-5", "name": "Claude Opus 5.5", "shortName": "Opus 5.5", "aliases": ["opus"], "curated": true},
      {"id": "claude-sonnet-5-5", "name": "Claude Sonnet 5.5", "shortName": "Sonnet 5.5", "aliases": ["sonnet"], "curated": true},
      {"id": "claude-opus-5", "name": "Claude Opus 5", "shortName": "Opus 5", "curated": true}]}]}
    """

    @Test func releasesAreNamedByVersionAndSplitCurrentFromOlder() throws {
        let claude = try #require(AgentCatalog(harnesses: json(harnesses), models: json(models)).harness("claude"))
        #expect(claude.models.first { $0.id == "claude-opus-5-5" }?.displayName == "Opus 5.5")
        #expect(claude.models.first { $0.id == "claude-opus-5" }?.isCurrent == false)
        #expect(claude.models.first { $0.id == "claude-sonnet-5-5" }?.isCurrent == true)
    }

    @Test func anAliasNamesItsRelease() throws {
        let claude = try #require(AgentCatalog(harnesses: json(harnesses), models: json(models)).harness("claude"))
        #expect(claude.model("opus")?.id == "claude-opus-5-5")
        #expect(claude.offeredDefaultModel == "claude-opus-5-5")
    }
}
