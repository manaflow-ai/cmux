import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextTabs
import CmuxNextWakeups
import Foundation
import Testing

/// Leo 2026-10-20: "After nightlies, have the things running, but have the views go back to where
/// they were." A chat's composer held more than acpmux's draft text: its attachment chips and shell
/// mode with its unrun command. Hibernation kept them in memory only, so a relaunch (Restart to
/// Update, SIGTERM's Quit and keep sessions, Cmd-Q) dropped them. The quit's window step now saves
/// what every chat page holds, live or released, and the next launch hands it to each tab's first
/// page with its handshake, once.
@MainActor @Suite(.serialized)
struct AgentPaneRelaunchWakeTests {
    static let thisMac = "install:agent-pane-relaunch-wake-test"
    static let work = BackgroundWork(label: "test.relaunch-wake")

    static func scoped(_ states: [String: AgentPaneWakeState]) -> AgentTabMap<AgentPaneWakeState> {
        var result = AgentTabMap<AgentPaneWakeState>()
        for (key, state) in states { result[AgentTabKey(machine: thisMac, key: key)] = state }
        return result
    }

    /// A tab store of one run, as the App wires it: tab records in a tree, pages on a page that
    /// never loads (a loopback port nobody serves), the wake file of the tag's state directory.
    static func run(file: URL, records: [String: AgentSessionRef]) -> AgentTabStore {
        let tabs = AgentTabStore(build: nil, registry: ActionRegistry(),
                                 environment: [AgentPaneSource.devURLVariable: "http://127.0.0.1:9/"], showcase: true)
        tabs.localHost = thisMac
        tabs.relaunchWake = AgentPaneRelaunchWake(file: file)
        let tree = DaemonStore()
        tabs.lookupScoped = { scoped in records[scoped.key].map { ($0, tree) } }
        tabs.listTabsScoped = { records.map { (key: $0.key, record: $0.value, machine: thisMac) } }
        tabs.tabsNamedScoped = { id in records[id] == nil ? [] : [AgentTabKey(machine: thisMac, key: id)] }
        return tabs
    }

    final class Asked { var count = 0 }

    static func ready(_ page: AgentPaneView) async throws -> [String: Any] {
        let reply = await page.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
        return try #require(reply["value"] as? [String: Any], "\(reply)")
    }

    @Test func aChatsComposerComesBackAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let records = [
            "tab_shown": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-shown", harness: "claude"),
            "tab_released": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-released", harness: "claude"),
        ]
        let shownHeld = AgentPaneWakeState(
            attachments: [AgentPaneWakeState.Attachment(id: "a1", kind: "image", name: "shot.png", mimeType: "image/png", size: 4, data: "iVBO")],
            shell: true, shellText: "git status", scrollAnchor: AgentPaneScrollAnchor(rowId: "row-12", offset: 40))
        let releasedHeld = AgentPaneWakeState(shell: true, shellText: "make test")

        // This run: one chat's page is live, the other's let go (hibernation) and its tab kept what it held.
        let before = Self.run(file: file, records: records)
        let shown = try #require(before.view(for: "tab_shown"))
        _ = try await Self.ready(shown)
        before.wakeStates[AgentTabKey(machine: Self.thisMac, key: "tab_released")] = releasedHeld
        // A tab that left every tree (closed elsewhere) keeps nothing.
        before.wakeStates[AgentTabKey(machine: Self.thisMac, key: "tab_gone")] = AgentPaneWakeState(shell: true, shellText: "rm -rf build")
        before.relaunchWake.read = { page, _ in page === shown ? shownHeld : nil }
        // The quit's window step (every relaunch's quit goes through it).
        await before.relaunchWake.save(before.relaunchWakeStates())

        // The next run: each tab's first page gets its chat's composer back with its handshake.
        let after = Self.run(file: file, records: records)
        after.wakeStates = Self.scoped(await after.relaunchWake.take(on: Self.work))
        #expect(after.wakeStates["tab_gone"] == nil, "a closed tab's composer was kept")
        let shownPage = try #require(after.view(for: "tab_shown"))
        let shownHandshake = try await Self.ready(shownPage)
        let shownWake = try #require(shownHandshake["wake"] as? [String: Any], "the live chat came back without its composer")
        let attachments = try #require(shownWake["attachments"] as? [[String: Any]])
        #expect(attachments.map { $0["name"] as? String } == ["shot.png"])
        #expect(attachments.first?["data"] as? String == "iVBO")
        #expect(shownWake["shell"] as? Bool == true)
        #expect(shownWake["shellText"] as? String == "git status")
        #expect((shownWake["scrollAnchor"] as? [String: Any])?["rowId"] as? String == "row-12")
        let releasedPage = try #require(after.view(for: "tab_released"))
        let releasedHandshake = try await Self.ready(releasedPage)
        let releasedWake = try #require(releasedHandshake["wake"] as? [String: Any], "the released chat came back without its composer")
        #expect(releasedWake["shellText"] as? String == "make test")

        // Handed back once: a crash after this launch never brings back chips already sent.
        let third = Self.run(file: file, records: records)
        third.wakeStates = Self.scoped(await third.relaunchWake.take(on: Self.work))
        #expect(third.wakeStates.isEmpty)
    }

    /// A subagent's unsent prompt (its pane's composer, webviews subagentDrafts.ts) has no acpmux
    /// session to keep it: it rides in its chat's wake state, which alone is not empty, so a tab
    /// holding only that keeps it through a relaunch (review of cmux#33280: "Drafts disappear after
    /// quitting").
    @Test func aSubagentsDraftComesBackAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let records = [
            "tab_chat": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-chat", harness: "claude"),
        ]
        // One draft past a tab's whole JSON budget (AgentPaneRelaunchWake.maximumTabBytes, 4 MiB): its
        // text goes to a file of its own, so it comes back.
        let long = String(repeating: "x", count: 4 * 1024 * 1024 + 1)
        let held = AgentPaneWakeState(subagentDrafts: [
            "s-chat\u{0}agent-1": .init(text: "check the flaky test first", at: 1_790_000_000_000),
            "s-chat\u{0}agent-2": .init(text: long, at: 1_790_000_001_000),
        ])
        #expect(!held.isEmpty, "a wake state holding only a subagent's draft counted as empty")

        let before = Self.run(file: file, records: records)
        before.wakeStates[AgentTabKey(machine: Self.thisMac, key: "tab_chat")] = held
        before.relaunchWake.read = { _, _ in nil }
        await before.relaunchWake.save(before.relaunchWakeStates())

        let after = Self.run(file: file, records: records)
        after.wakeStates = Self.scoped(await after.relaunchWake.take(on: Self.work))
        let page = try #require(after.view(for: "tab_chat"))
        let handshake = try await Self.ready(page)
        let wake = try #require(handshake["wake"] as? [String: Any], "the chat came back without its subagent's draft")
        let drafts = try #require(wake["subagentDrafts"] as? [String: [String: Any]], "the chat came back without its subagents' drafts")
        #expect(drafts["s-chat\u{0}agent-1"]?["text"] as? String == "check the flaky test first")
        #expect((drafts["s-chat\u{0}agent-1"]?["at"] as? NSNumber)?.doubleValue == 1_790_000_000_000)
        #expect((drafts["s-chat\u{0}agent-2"]?["text"] as? String)?.count == long.count, "the draft past the tab's JSON budget was dropped")
    }

<<<<<<< ours
    /// A subagent's pane (a tab on its chat's session, opened with a `subagent:` reveal) whose page
    /// let go, while hidden or at a quit, comes back on that subagent, never as its chat's own pane:
    /// the reveal was the first page's only, so the wake state keeps the subagent, and it alone is
    /// not empty.
    @Test func aSubagentsPaneComesBackOnItsSubagent() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let records = [
            "tab_sub": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-chat", harness: "claude"),
        ]
        let held = AgentPaneWakeState(subagentPane: "agent-1")
        #expect(!held.isEmpty, "a wake state holding only its pane's subagent counted as empty")
        // The page's answer (webviews pane/paneSnapshot.ts) decodes into it.
        let answered = try JSONDecoder().decode(AgentPaneWakeState.self, from: Data(#"{"subagentPane":"agent-1"}"#.utf8))
        #expect(answered.subagentPane == "agent-1")

        let before = Self.run(file: file, records: records)
        before.wakeStates[AgentTabKey(machine: Self.thisMac, key: "tab_sub")] = held
        before.relaunchWake.read = { _, _ in nil }
        await before.relaunchWake.save(before.relaunchWakeStates())

        let after = Self.run(file: file, records: records)
        after.wakeStates = Self.scoped(await after.relaunchWake.take(on: Self.work))
        let page = try #require(after.view(for: "tab_sub"))
        let handshake = try await Self.ready(page)
        let wake = try #require(handshake["wake"] as? [String: Any], "the subagent's pane came back with no wake state")
        #expect(wake["subagentPane"] as? String == "agent-1", "the subagent's pane came back as its chat's")
        // The wake is the restored page's only: a page built again after it (a crash, a reload) gets the subagent from the host.
        #expect(try await Self.ready(page)["subagentPane"] as? String == "agent-1", "a reload after a wake came back as the chat's")
    }

    /// A subagent's pane whose page is built again while it shows (a crash, a reload, a live web swap:
    /// no release, so no wake state) comes back on the subagent its last page showed, never as its
    /// chat: the app's reveal is the first page's only, and each fresh page gets `subagentPane`, which
    /// the page keeps current (`chat.subagentShown`). A reconnect keeps what its page shows and gets none.
    @Test func aSubagentsPaneRebuiltWhileShownStaysOnItsSubagent() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = [
            "tab_sub": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-chat", harness: "claude"),
        ]
        let tabs = Self.run(file: directory.appending(path: AgentPaneRelaunchWake.fileName), records: records)
        let page = try #require(tabs.view(for: "tab_sub"))
        page.model.pendingRevealTurn = "subagent:agent-1"
        let first = try await Self.ready(page)
        #expect(first["revealTurn"] as? String == "subagent:agent-1")
        let rebuilt = try await Self.ready(page)
        #expect(rebuilt["revealTurn"] == nil, "the app's reveal is the first page's only")
        #expect(rebuilt["subagentPane"] as? String == "agent-1", "a rebuilt page came back as the chat's")

        // The page opened another of the chat's subagents in place: the next page opens on that one.
        _ = await page.model.respond(to: AgentPaneRequest(body: ["method": "chat.subagentShown", "params": ["subagent": "agent-2", "title": "Two"]]))
        #expect(try await Self.ready(page)["subagentPane"] as? String == "agent-2")

        // A reconnect's page is still mounted on what it shows.
        let reconnect = await page.model.respond(to: AgentPaneRequest(body: ["method": "ready", "params": ["reconnect": true]]))
        let reconnected = try #require(reconnect["value"] as? [String: Any], "\(reconnect)")
        #expect(reconnected["subagentPane"] == nil, "a reconnect moved its page off what it showed")

        // The page went back to the chat in place: the next page is the chat's.
        _ = await page.model.respond(to: AgentPaneRequest(body: ["method": "chat.subagentShown", "params": [:]]))
        #expect(try await Self.ready(page)["subagentPane"] == nil)
    }

    /// Only a subagent's reveal opens a subagent's pane, and only while the tab shows its chat.
    @Test func onlyASubagentRevealOpensASubagentsPane() {
        #expect(AgentPaneShownSubagent(reveal: "turn-12", session: "s-chat") == nil)
        #expect(AgentPaneShownSubagent(reveal: "subagent:", session: "s-chat") == nil)
        #expect(AgentPaneShownSubagent(reveal: "subagent:agent-1", session: nil) == nil)
        let shown = AgentPaneShownSubagent(reveal: "subagent:agent-1", session: "s-chat")
        #expect(shown?.subagent(of: "s-chat") == "agent-1")
        #expect(shown?.subagent(of: "s-other") == nil)
        #expect(shown?.subagent(of: nil) == nil)
    }

=======
    /// A subagent's pane (a tab on its chat's session, opened with a `subagent:` reveal) whose page
    /// let go, while hidden or at a quit, comes back on that subagent, never as its chat's own pane:
    /// the reveal was the first page's only, so the wake state keeps the subagent, and it alone is
    /// not empty.
    @Test func aSubagentsPaneComesBackOnItsSubagent() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let records = [
            "tab_sub": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-chat", harness: "claude"),
        ]
        let held = AgentPaneWakeState(subagentPane: "agent-1")
        #expect(!held.isEmpty, "a wake state holding only its pane's subagent counted as empty")
        // The page's answer (webviews pane/paneSnapshot.ts) decodes into it.
        let answered = try JSONDecoder().decode(AgentPaneWakeState.self, from: Data(#"{"subagentPane":"agent-1"}"#.utf8))
        #expect(answered.subagentPane == "agent-1")

        let before = Self.run(file: file, records: records)
        before.wakeStates[AgentTabKey(machine: Self.thisMac, key: "tab_sub")] = held
        before.relaunchWake.read = { _, _ in nil }
        await before.relaunchWake.save(before.relaunchWakeStates())

        let after = Self.run(file: file, records: records)
        after.wakeStates = Self.scoped(await after.relaunchWake.take(on: Self.work))
        let page = try #require(after.view(for: "tab_sub"))
        let handshake = try await Self.ready(page)
        let wake = try #require(handshake["wake"] as? [String: Any], "the subagent's pane came back with no wake state")
        #expect(wake["subagentPane"] as? String == "agent-1", "the subagent's pane came back as its chat's")
    }

>>>>>>> theirs
    /// A restored New Tab page with chips from the last quit never adopts the prewarmed spare (its
    /// handshake is long past): it gets a page of its own whose handshake carries them, and the
    /// state is gone from the store, so no later page brings it back.
    @Test func aRestoredNewTabPageGetsItsComposerInsteadOfTheSpare() async throws {
        let store = DaemonStore()
        var page = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        page.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.thisMac))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let tabs = AgentTabStore(build: nil, registry: ActionRegistry.standard(),
                                 environment: [AgentPaneSource.devURLVariable: "http://127.0.0.1:9"], showcase: true)
        tabs.localHost = Self.thisMac
        tabs.lookupScoped = { key in store.tab(id: key.key)?.agentSession.map { ($0, store) } }
        let handler = NewTabPageHandler(open: { _, _ in }, jump: { _, _ in }, editShortcut: { _ in })
        tabs.firstPageNewTab = { _, _ in (AgentPaneNewTab(kind: .agent), handler) }
        tabs.blankChatHandler = { _ in handler }
        let spare = try #require(tabs.makeSpare(AgentPaneNewTab(kind: .agent)))
        tabs.takeSpare = { _ in spare }
        let key = try #require(store.tab(surface: 1)?.id)
        tabs.wakeStates[key] = AgentPaneWakeState(shell: true, shellText: "npm run dev")

        let view = try #require(tabs.view(for: key))
        #expect(view !== spare, "the restored page adopted the spare and dropped its composer")
        #expect(tabs.wakeStates[key] == nil, "the restored state stayed in the store")
        let wake = try #require(try await Self.ready(view)["wake"] as? [String: Any], "the restored New Tab page lost its composer")
        #expect(wake["shellText"] as? String == "npm run dev")
    }

    /// A live page that does not answer in time, or whose own ready has not come yet (only a
    /// reconnect handshake), keeps the state it was built with instead of saving nothing.
    @Test func aPageThatDoesNotAnswerKeepsItsState() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        let records = ["tab_slow": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-slow", harness: "claude")]
        let tabs = Self.run(file: directory.appending(path: AgentPaneRelaunchWake.fileName), records: records)
        let held = AgentPaneWakeState(shell: true, shellText: "cargo test")
        tabs.wakeStates[AgentTabKey(machine: Self.thisMac, key: "tab_slow")] = held
        let page = try #require(tabs.view(for: "tab_slow"))
        _ = await page.model.respond(to: AgentPaneRequest(body: ["method": "ready", "params": ["reconnect": true]]))
        try #require(page.model.hasHandshake, "the reconnect handshake did not run")
        let asked = Asked()
        tabs.relaunchWake.read = { _, _ in
            asked.count += 1
            return nil
        }
        #expect(await tabs.relaunchWakeStates()["tab_slow"] == held, "a page that had not taken its state dropped it")
        #expect(asked.count == 0, "a page that had not taken its state was asked for one")

        // After its ready took the state, a page that does not answer in time keeps what it was given.
        _ = try await Self.ready(page)
        #expect(tabs.wakeStates["tab_slow"] == nil && page.model.pendingWake == nil)
        #expect(await tabs.relaunchWakeStates()["tab_slow"] == held, "a page that did not answer in time saved nothing over it")
        #expect(asked.count == 1)
    }

    /// Leo 2026-10-20: four screenshots pasted into a chat's composer were gone after a relaunch,
    /// while the draft's text came back. Their base64 went into the JSON, past a tab's 4 MB cap, so
    /// the tab's whole composer was dropped. Each attachment's bytes are now a file of their own in
    /// the state directory: the JSON stays small, the screenshots come back whole as the chips'
    /// thumbnails, and their files go once the launch takes them.
    @Test func pastedScreenshotsComeBackAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let folder = directory.appending(path: AgentPaneRelaunchWake.attachmentsDirectoryName)
        let records = ["tab_chat": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-chat", harness: "claude")]
        // Four Retina screenshots of 1.5 MB each: 8 MB of base64 together.
        let shots = (1...4).map { index in
            var bytes = Data(repeating: UInt8(index), count: 1_500_000)
            bytes.replaceSubrange(0..<8, with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            return bytes
        }
        let chips = shots.enumerated().map { index, bytes in
            AgentPaneWakeState.Attachment(id: "shot-\(index)", kind: "image", name: "Screenshot \(index).png",
                                          mimeType: "image/png", size: Double(bytes.count), data: bytes.base64EncodedString())
        }
        let link = AgentPaneWakeState.Attachment(id: "link", kind: "link", name: "notes", mimeType: "inode/directory", size: 0, path: "/tmp/notes")
        let held = AgentPaneWakeState(attachments: chips + [link])

        // This run: the chat's page holds the four screenshots when the app quits.
        let before = Self.run(file: file, records: records)
        let page = try #require(before.view(for: "tab_chat"))
        _ = try await Self.ready(page)
        before.relaunchWake.read = { _, _ in held }
        await before.relaunchWake.save(before.relaunchWakeStates())
        let size = try #require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, "the quit saved no composer")
        #expect(size < 16 * 1024, "the screenshots' bytes went into the JSON (\(size) bytes)")
        let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(copies.count == 4 && copies.allSatisfy { $0.pathExtension == "png" }, "\(copies.map(\.lastPathComponent))")
        let copied = try Set(copies.map { try Data(contentsOf: $0) })
        #expect(copied == Set(shots), "a copied screenshot's bytes changed")

        // The next run: the chat's first page gets the four screenshots back with its handshake.
        let after = Self.run(file: file, records: records)
        after.wakeStates = Self.scoped(await after.relaunchWake.take(on: Self.work))
        #expect(!FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: folder.path),
                "the launch left the saved composer behind, so a chip sent in this run could come back")
        let restoredPage = try #require(after.view(for: "tab_chat"))
        let restored = try #require(try await Self.ready(restoredPage)["wake"] as? [String: Any], "the chat came back without its screenshots")
        let attachments = try #require(restored["attachments"] as? [[String: Any]])
        #expect(attachments.map { $0["name"] as? String } == chips.map(\.name) + ["notes"])
        #expect(attachments.prefix(4).map { ($0["data"] as? String).flatMap { Data(base64Encoded: $0) } } == shots,
                "a screenshot came back without its bytes, so its chip has no thumbnail")
        #expect(attachments.last?["path"] as? String == "/tmp/notes", "a linked folder came back without its path")

        // Sent before the next quit: that quit saves nothing, and no copy is left behind.
        await after.relaunchWake.save([:])
        #expect(!FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: folder.path))
    }

    /// The saves before chips' contents went to files (contents inline in the JSON) still come back.
    @Test func oldSavesStillRestore() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let store = AgentPaneRelaunchWake(file: file)
        let small = AgentPaneWakeState(attachments: [
            AgentPaneWakeState.Attachment(id: "s", kind: "image", name: "s.png", mimeType: "image/png", size: 3, data: "AAAA"),
            AgentPaneWakeState.Attachment(id: "t", kind: "text", name: "t.txt", mimeType: "text/plain", size: 2, text: "hi"),
        ])
        let inline = ["tab_old": AgentPaneWakeState(attachments: small.attachments, shell: true, shellText: "ls")]
        try JSONEncoder().encode(inline).write(to: file)
        #expect(await store.take(on: Self.work) == inline, "a save the last build wrote did not come back")
    }

    /// Leo 2026-10-26: attachments take arbitrarily large files of any type, with no size cap. A tab
    /// whose chips held more than 128 MB, or whose text chip passed a tab's 4 MB of JSON, lost its
    /// whole composer at a relaunch. Every chip's contents, bytes and text alike, are files of their
    /// own now, so the JSON keeps only the chips' names and kinds.
    @Test func chipsPastTheOldBudgetsComeBackAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let folder = directory.appending(path: AgentPaneRelaunchWake.attachmentsDirectoryName)
        // A 129 MB recording: past the 128 MB every tab's chips used to share.
        let recording = Data(repeating: 7, count: 129 * 1024 * 1024)
        let big = AgentPaneWakeState(attachments: [
            AgentPaneWakeState.Attachment(id: "rec", kind: "audio", name: "Recording.m4a", mimeType: "audio/mp4",
                                          size: Double(recording.count), data: recording.base64EncodedString()),
        ])
        // A 6 MB log as a text chip: past a tab's 4 MB of JSON when its text went inline.
        let log = String(repeating: "build log line\n", count: 400_000)
        let text = AgentPaneWakeState(attachments: [
            AgentPaneWakeState.Attachment(id: "log", kind: "text", name: "build.log", mimeType: "text/plain",
                                          size: Double(log.utf8.count), text: log),
        ], shell: true, shellText: "make")
        let store = AgentPaneRelaunchWake(file: file)
        await store.save(["tab_big": big, "tab_text": text])
        let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        #expect(size.map { $0 < 16 * 1024 } == true, "the quit saved no composer, or a chip's contents went into the JSON (\(String(describing: size)) bytes)")

        let restored = await store.take(on: Self.work)
        #expect(restored["tab_big"] == big, "the recording's tab came back without its composer")
        #expect(restored["tab_text"] == text, "the text chip's tab came back without its composer")
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the launch left the chips' files behind")
    }

    /// A pasted chip's text is a file of its own too: the JSON never holds it, it comes back whole,
    /// and a later save without the chip leaves no file of it.
    @Test func aLargePastedChipComesBackAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let folder = directory.appending(path: AgentPaneRelaunchWake.attachmentsDirectoryName)
        let paste = (0..<300_000).map { "pasted line \($0)\n" }.joined()
        try #require(paste.utf8.count > 5_000_000)
        let held = AgentPaneWakeState(attachments: [
            AgentPaneWakeState.Attachment(id: "paste", kind: "pasted", name: "Pasted text", mimeType: "text/plain",
                                          size: Double(paste.utf8.count), text: paste),
        ])
        await AgentPaneRelaunchWake(file: file).save(["tab_paste": held, "tab_shell": AgentPaneWakeState(shell: true, shellText: "ls")])
        let json = try Data(contentsOf: file)
        #expect(json.count < 16 * 1024, "the paste's text went into the JSON (\(json.count) bytes)")
        #expect(json.range(of: Data("pasted line 12345".utf8)) == nil, "the JSON holds the paste's text")
        let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(copies.count == 1 && copies.allSatisfy { $0.hasSuffix(".txt") }, "\(copies)")

        // The next run's launch gets it back whole.
        #expect(await AgentPaneRelaunchWake(file: file).take(on: Self.work)["tab_paste"] == held)

        // Saved again without the chip: no file of it is left.
        await AgentPaneRelaunchWake(file: file).save(["tab_shell": AgentPaneWakeState(shell: true, shellText: "ls")])
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the paste's text file outlived its chip")
    }

    /// Slice (c) of the main-thread sweep: the launch read the states (up to 8 MB) and their attachments'
    /// files on the main thread as it made the tab store.
    @Test func theSavedStatesAreReadOffTheMainThread() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let held = AgentPaneWakeState(shell: true, shellText: "ls")
        await AgentPaneRelaunchWake(file: file).save(["tab_a": held])
        let probe = LaunchReadProbe()
        #expect(await AgentPaneRelaunchWake(file: file, reader: probe.reader).take(on: Self.work) == ["tab_a": held])
        #expect(probe.reads == [false], "the saved states were read on the main thread")
    }

    /// The launch reads the states off the main thread from its start: a page made before the read ends still
    /// gets its chat's composer with its first handshake (the handshake waits, never the main thread).
    @Test func aPageMadeBeforeTheReadEndsStillGetsItsComposer() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let records = ["tab_chat": AgentSessionRef(host: Self.thisMac, hostName: "This Mac", session: "s-chat", harness: "claude")]
        let held = AgentPaneWakeState(shell: true, shellText: "make test")
        await AgentPaneRelaunchWake(file: file).save(["tab_chat": held])

        let probe = LaunchReadProbe(held: true)
        let tabs = Self.run(file: file, records: records)
        tabs.relaunchWake = AgentPaneRelaunchWake(file: file, reader: probe.reader)
        tabs.relaunchWake.begin(on: Self.work)
        let started = await probe.waitForStart()
        #expect(started, "the read never started")
        let page = try #require(tabs.view(for: "tab_chat"))
        // task-owner: the page's first ready; awaited below.
        let ready = Task { ((try await Self.ready(page))["wake"] as? [String: Any])?["shellText"] as? String }
        probe.release()
        #expect(try await ready.value == "make test", "a page made while the read ran lost its composer")
        #expect(probe.reads == [false], "the saved states were read on the main thread")
        #expect(!tabs.relaunchWake.mayHold("tab_chat"), "the state stayed in the store, so a later page could bring it back")
    }

    /// A chat whose page holds nothing saves nothing, and with nothing held the file goes.
    @Test func anEmptyComposerLeavesNoFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relaunch-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentPaneRelaunchWake.fileName)
        let store = AgentPaneRelaunchWake(file: file)
        await store.save(["tab_a": AgentPaneWakeState(shell: true, shellText: "ls")])
        #expect(FileManager.default.fileExists(atPath: file.path), "a held shell command was not saved")
        await store.save(["tab_a": AgentPaneWakeState()])
        #expect(!FileManager.default.fileExists(atPath: file.path), "an empty composer left a file")
    }

    /// The page's own wait before it answers (schemas/agent-pane/wake-state.json `draftSettleMs`,
    /// which webviews composerDraft.ts reads as DRAFT_SETTLE_MS).
    static func pageDraftSettle() throws -> Duration {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("schemas/agent-pane/wake-state.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return .milliseconds(try #require(object["draftSettleMs"] as? Int))
    }

    /// Review of #22919 at ce9cd46, finding 1: the quit asked each chat page within 250 ms, but the
    /// page first waits up to its draft settle time for the typed draft to reach acpmux, and a late
    /// answer is dropped: the chat kept the state of its last handshake, losing every chip added
    /// since, the shell command and the scroll place (a sent chip came back). The host's ask must
    /// outlast the page's settle, with room for a large chip to cross the bridge.
    @Test func theQuitAsksLongerThanThePageSettlesItsDraft() throws {
        let settle = try Self.pageDraftSettle()
        let largeChip: Duration = .milliseconds(500)
        #expect(AgentPaneRelaunchWake.askLimit >= settle + largeChip,
                "the host gives up at \(AgentPaneRelaunchWake.askLimit), the page may answer only after \(settle)")
    }

    /// The composer step starts after the person's other saves, each under its limit; its asks and
    /// its write still end inside the keep quit's deadline (the quit waits for it past its own limit).
    @Test func theComposerAskFitsTheKeepQuitDeadline() throws {
        let steps = QuitSaveSteps(remoteSnapshots: {}, agentComposers: {}, agentImages: {}, terminalFrames: {}, browserRecords: {},
                                  windows: {}, stopSavingWindows: {}, sidebar: {}, homeCache: {}, cloud: {})
        let before = try #require(steps.steps.firstIndex { $0.name == "agent_composers" })
        let startsBy = steps.steps[..<before].reduce(QuitDeadline.quitMarkLimit) { $0 + $1.limit }
        let write: Duration = .milliseconds(300)
        #expect(startsBy + AgentPaneRelaunchWake.askLimit + write + QuitDeadline.replyMargin <= QuitDeadline.keepQuitLimit,
                "the composer step starts by \(startsBy) and asks for \(AgentPaneRelaunchWake.askLimit): past the deadline")
    }
}
