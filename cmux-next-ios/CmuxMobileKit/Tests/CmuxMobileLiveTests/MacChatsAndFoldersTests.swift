import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// Every chat on the Mac (acpmux's device chat index), opening one as the Mac does, and the Mac's
/// folders: the replies the phone reads and the lines it sends, at the backend's pure boundary.
@Suite struct MacChatsAndFoldersTests {
    static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    static func session(_ text: String) throws -> AcpmuxSession {
        try #require(AcpmuxSession(json(text)))
    }

    // MARK: The device chat index

    @Test func indexRowsListEveryAgentsChatsByKey() throws {
        let reply = try Self.json(#"""
        {"ready":true,"enabled":true,"nextCursor":"k18c.00ff","chats":[
          {"key":"claude-code:aaa","harness":"claude-code","sessionId":"aaa","title":"Fix the list","cwd":"/Users/me/app",
           "updatedMs":1700000000000,"archived":false,"resume":{"kind":"adopt"},"attention":null,"parent":null},
          {"key":"codex:bbb","harness":"codex","sessionId":"bbb","title":null,"cwd":"/tmp","updatedMs":1600000000000,
           "archived":true,"resume":{"kind":"argv","argv":["codex","resume","bbb"],"cwdNeeded":true},"attention":{"kind":"permission"}},
          {"key":"claude-code:sub","harness":"claude-code","sessionId":"sub","updatedMs":1,"resume":{"kind":"adopt"},"parent":"claude-code:aaa"}
        ]}
        """#)
        let page = MacChatsAndFoldersTests.indexPage(reply, running: [:])
        #expect(page.nextCursor == "k18c.00ff")
        // The subagent's chat lists under its parent, not as a row.
        #expect(page.chats.map(\.id) == ["claude-code:aaa", "codex:bbb"])
        let claude = page.chats[0]
        #expect(claude.harness == "claude")
        #expect(claude.cwd == "/Users/me/app")
        #expect(claude.status == "idle")
        #expect(claude.sessionID == nil)
        #expect(claude.origin == .index(key: "claude-code:aaa", session: nil, resume: "adopt"))
        #expect(claude.updatedAt == Date(timeIntervalSince1970: 1_700_000_000))
        let codex = page.chats[1]
        #expect(codex.harness == "codex")
        #expect(codex.archived)
        // Its agent waits on the person (the activity's attention).
        #expect(codex.status == "waiting")
        #expect(codex.displayTitle == "New chat")
    }

    @MainActor static func indexPage(_ reply: JSONValue, running: [String: AcpmuxSession]) -> AgentChatPage {
        LiveWorkspaceCreationBackend.indexChatPage(reply, running: running)
    }

    @MainActor @Test func aChatASessionRunsTakesItsLiveState() throws {
        let running = try Self.session(#"""
        {"sessionId":"sess-1","name":"","harness":"claude","cwd":"/Users/me/app","status":"running","pendingPermissions":0,
         "lastSeq":3,"title":"Live title","agentSessionId":"aaa","lastPrompt":"keep going"}
        """#)
        let byKey = LiveWorkspaceCreationBackend.sessionsByChatKey([running])
        #expect(Array(byKey.keys) == ["claude-code:aaa"])
        let reply = try Self.json(#"""
        {"ready":true,"chats":[{"key":"claude-code:aaa","title":"Fix the list","cwd":"/Users/me/app","updatedMs":1,"resume":{"kind":"adopt"}}]}
        """#)
        let chat = try #require(Self.indexPage(reply, running: byKey).chats.first)
        #expect(chat.status == "running")
        #expect(chat.isActive)
        #expect(chat.sessionID == "sess-1")
        #expect(chat.lastPrompt == "keep going")
    }

    @MainActor @Test func aPeersSessionIsNeverAChatOfThisMac() throws {
        let peer = try Self.session(#"""
        {"sessionId":"p","name":"","harness":"codex","cwd":"/x","status":"idle","pendingPermissions":0,"lastSeq":0,"agentSessionId":"z","peer":"studio"}
        """#)
        #expect(LiveWorkspaceCreationBackend.chatKey(of: peer) == nil)
    }

    @Test func listCursorsSayWhichListTheyPage() {
        #expect(LiveWorkspaceCreationBackend.sessionsCursor("s:abc") == "abc")
        // A page kept by an older app run had no mark: it is a sessions page.
        #expect(LiveWorkspaceCreationBackend.sessionsCursor("abc") == "abc")
        #expect(LiveWorkspaceCreationBackend.acpmuxHarness(indexHarness: "claude-code") == "claude")
        #expect(LiveWorkspaceCreationBackend.acpmuxHarness(indexHarness: "cursor-agent") == "cursor-agent")
    }

    // MARK: Opening a chat as the Mac does

    static let indexed = AgentChatListing(id: "claude-code:aaa", title: "Fix", harness: "claude", cwd: "/Users/me/app",
                                          status: "idle", updatedAt: nil, archived: false,
                                          origin: .index(key: "claude-code:aaa", session: nil, resume: "adopt"))

    @Test func anAdoptPlanStartsItsSessionNew() async throws {
        let plan = try Self.json(#"""
        {"key":"claude-code:aaa","cwd":"/Users/me/app","needsFolder":null,"kind":"adopt","family":"claude",
         "adopt":{"harness":"claude","agentSessionId":"aaa"},
         "sessionNew":{"cwd":"/Users/me/app","mcpServers":[],"_meta":{"acpmux":{"harness":"claude","adopt":{"harness":"claude","agentSessionId":"aaa"}}}}}
        """#)
        let sent = Sent()
        let opened = try await LiveWorkspaceCreationBackend.open(plan: plan, chat: Self.indexed) { params in
            await sent.keep(params)
            return try Self.json(#"{"sessionId":"sess-new"}"#)
        }
        #expect(opened == .session(harness: "claude", session: "sess-new"))
        // The plan's own params, unchanged: no policy of the phone's (the Mac's start level applies).
        let params = try #require(await sent.params)
        #expect(params == plan["sessionNew"])
        #expect(params["_meta"]?["acpmux"]?["policy"] == nil)
    }

    actor Sent {
        var params: JSONValue?
        func keep(_ value: JSONValue) { params = value }
    }

    @Test func aTerminalPlanTypesItsResumeLineInTheChatsFolder() async throws {
        let plan = try Self.json(#"""
        {"key":"codex:bbb","cwd":"/Users/me/it's here","kind":"terminal",
         "terminal":{"argv":["codex","resume","bbb"],"env":{"CODEX_HOME":"/Users/me/.codex-work"}}}
        """#)
        let opened = try await LiveWorkspaceCreationBackend.open(plan: plan, chat: Self.indexed) { _ in
            Issue.record("a terminal plan starts no session")
            return .null
        }
        #expect(opened == .terminal(line: #"cd '/Users/me/it'\''s here' && CODEX_HOME='/Users/me/.codex-work' 'codex' 'resume' 'bbb'"# + "\n"))
    }

    @Test func aResumeLineAShellCouldEditIsNeverTyped() {
        #expect(LiveWorkspaceCreationBackend.terminalLine(argv: ["codex", "resume\u{7}x"], folder: "/tmp") == nil)
        #expect(LiveWorkspaceCreationBackend.terminalLine(argv: ["codex"], env: ["BAD NAME": "x"], folder: "/tmp") == nil)
        #expect(LiveWorkspaceCreationBackend.terminalLine(argv: ["codex"], env: ["1X": "x"], folder: "/tmp") == nil)
        #expect(LiveWorkspaceCreationBackend.terminalLine(argv: [], folder: "/tmp") == nil)
        #expect(LiveWorkspaceCreationBackend.terminalLine(argv: ["amp", "threads", "continue"], folder: "") == "'amp' 'threads' 'continue'\n")
    }

    @Test func readOnlyAndMissingFoldersAreSaid() async throws {
        let readOnly = try Self.json(#"{"key":"k:1","kind":"readOnly","readOnly":{"path":"/x"}}"#)
        await #expect(throws: WorkspaceCreationError.self) {
            _ = try await LiveWorkspaceCreationBackend.open(plan: readOnly, chat: Self.indexed) { _ in .null }
        }
        let gone = try Self.json(#"{"key":"k:1","needsFolder":{"reason":"the chat's folder /old was deleted or moved; pick one"}}"#)
        do {
            _ = try await LiveWorkspaceCreationBackend.open(plan: gone, chat: Self.indexed) { _ in .null }
            Issue.record("a chat with no folder opened")
        } catch let error as WorkspaceCreationError {
            #expect(error.isForPerson)
            #expect(error.message.contains("/old was deleted"))
        }
    }

    // MARK: The Mac's folders

    @Test func aFolderPageReadsEntriesAsAcpmuxSortedThem() throws {
        let reply = try Self.json(#"""
        {"path":"/Users/me","parent":"/Users","home":"/Users/me","total":402,"nextCursor":"200",
         "entries":[{"name":"Development","path":"/Users/me/Development","kind":"folder","hidden":false},
                    {"name":".ssh","path":"/Users/me/.ssh","kind":"folder","hidden":true},
                    {"name":"notes.md","path":"/Users/me/notes.md","kind":"file","hidden":false},
                    {"name":"link","path":"/Users/me/link","kind":"link"}]}
        """#)
        let page = try #require(LiveWorkspaceCreationBackend.folderPage(reply, hidden: true))
        #expect(page.path == "/Users/me")
        #expect(page.parent == "/Users")
        #expect(page.nextCursor == "200")
        #expect(page.total == 402)
        #expect(page.entries.map(\.name) == ["Development", ".ssh", "notes.md", "link"])
        #expect(page.entries.map(\.kind) == [.folder, .folder, .file, .link])
        #expect(page.entries[1].hidden)
        #expect(!page.entries[2].opens)
    }

    @Test func anOlderMacsSubfoldersAreFoldersWithHiddenOnesLeftOut() throws {
        let reply = try Self.json(#"""
        {"path":"/","parent":null,"home":"/Users/me","directories":["/Applications","/Users","/.vol"]}
        """#)
        let shown = try #require(LiveWorkspaceCreationBackend.folderPage(reply, hidden: false))
        #expect(shown.parent == nil)
        #expect(shown.entries.map(\.path) == ["/Applications", "/Users"])
        #expect(shown.nextCursor == nil)
        let all = try #require(LiveWorkspaceCreationBackend.folderPage(reply, hidden: true))
        #expect(all.entries.map(\.name) == ["Applications", "Users", ".vol"])
    }
}
