import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-03: "the agent GUI must be agnostic to whether Codex is real or fake. The GUI runs
/// on top of it and can't tell the difference." The stress fleet's chats are a Mac's acpmux
/// spoken on the phone (``StressCodexMac``): its records are Codex's as acpmux journals them, they
/// go through the real hub, source, records mapping and chat store, and no code that draws a chat
/// or a list knows the stress path exists.
@MainActor
@Suite struct StressCodexMacTests {
    // MARK: The records are Codex's, as acpmux relays them

    /// Every recorded record maps to chat events through the mapping a paired Mac's records take,
    /// and the turns cover what a Codex chat shows.
    @Test func everyRecordedRecordMapsAsAMacsDoes() throws {
        let turns = StressCodexMac.turns(StressCodexTurns.document)
        #expect(turns.count >= 10)
        let mapper = AcpmuxRecords(sessionID: "s")
        var updates: Set<String> = []
        var toolKinds: Set<ACPToolCall.Kind> = []
        var diffs = 0
        for turn in turns {
            let records = turn.records + (turn.afterAllow?.records ?? []) + (turn.afterDecline?.records ?? [])
            // A Codex plan is not drawn on the phone since #73639, from a Mac or from here.
            for record in records where record["dir"]?.stringValue == "in" && record["kind"]?.stringValue != "plan" {
                let events = mapper.map(record)
                #expect(!events.isEmpty, "a Codex update the phone cannot decode: \(record)")
                for case .update(let update) in events {
                    updates.insert(record["kind"]?.stringValue ?? "")
                    if case .toolCall(let call) = update {
                        toolKinds.insert(call.kind)
                        diffs += call.content.filter { if case .diff = $0 { true } else { false } }.count
                    }
                    if case .toolCallUpdate(let call) = update {
                        diffs += (call.content ?? []).filter { if case .diff = $0 { true } else { false } }.count
                    }
                }
            }
            for record in records where record["kind"]?.stringValue == "permission_request" {
                #expect(mapper.map(record).contains { if case .permissionRequest = $0 { true } else { false } })
            }
        }
        #expect(turns.contains { $0.records.contains { $0["kind"]?.stringValue == "plan" } }, "Codex's plan updates are recorded")
        for kind in ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update"] {
            #expect(updates.contains(kind), "no \(kind): \(updates.sorted())")
        }
        #expect(toolKinds.isSuperset(of: [.execute, .edit, .fetch]), "\(toolKinds)")
        #expect(diffs > 0)
        #expect(turns.contains { $0.result["status"]?.stringValue == "failed" })
        #expect(!StressCodexTurns.json.lowercased().contains("mock"), "nothing a chat shows names a mock")
    }

    // MARK: Through the real hub, source and store

    static func rows(_ count: Int, waiting: Bool) -> [Workspace] {
        var rows = StressMockPlan.workspaces(count: count, seed: 5)
        for index in rows.indices {
            rows[index].tabs[0].agentStatus = waiting ? .waiting : nil
            rows[index].tabs[0].waitingFor = waiting ? .permission : nil
        }
        return rows
    }

    /// Waits for `until` while the Mac plays its turns. The bound counts only time the test process
    /// was awake (``AwakeDeadline``) and only ends a wait that would hang; the checks after it
    /// decide. It was 10 s of wall clock, which a busy runner spent before the Mac's ask arrived
    /// (T38: `store.pendingPermission` nil on a loaded fleet Mac).
    func settle(_ seconds: Double = 60, _ until: () async -> Bool) async {
        var deadline = AwakeDeadline(.milliseconds(Int(seconds * 1000)))
        while !(await until()), deadline.hasTimeLeft() {
            try? await Task.sleep(for: .milliseconds(10)) // test: the poll interval of a watchdog wait, not a timing
        }
    }

    /// A chat waiting on an approval in the list opens on it: two earlier Codex turns, the ask, and
    /// once allowed the rest of the turn, its row moving as a Mac's tree moves it.
    @Test func aWaitingChatOpensOnItsApprovalAndRunsOnceAllowed() async throws {
        let reported = Reported()
        let mac = StressCodexMac(turns: StressCodexMac.turns(StressCodexTurns.document),
                                 recordedCwd: StressCodexTurns.document["cwd"]?.stringValue ?? "", speed: 40) { tab, activity in
            await reported.add(tab, activity)
        }
        let rows = Self.rows(3, waiting: true)
        await mac.setSessions(rows)
        let hub = AcpmuxHub()
        await hub.bind(mac.channel())
        #expect(hub.isReady)
        #expect(hub.sessions.count == 3)
        // Named as acpmux names a Codex chat (`codex-N`), which is no chat name of its own.
        #expect(hub.sessions.values.allSatisfy { $0.harness == "codex" && $0.chatName == nil })

        let tab = rows[0].tabs[0]
        let session = try #require(StressMockPlan.sessionID(forTab: tab.id))
        let summary = AgentSessionSummary(id: tab.id, name: tab.title, harness: tab.harness ?? "", agentName: "Codex",
                                          cwd: rows[0].directory, workspaceTitle: rows[0].title, macName: "Mac Studio")
        let store = AgentChatStore(source: hub.source(sessionID: session, summary: summary))
        await settle { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission)
        let asking = try #require(store.turns.last).id
        #expect(store.turns.count == 3, "two earlier turns and the asking one")
        #expect(store.turns.dropLast().allSatisfy { $0.status == .completed })
        #expect(store.turns.contains { turn in turn.items.contains { if case .tool = $0 { true } else { false } } })
        #expect(!ask.request.options.isEmpty)
        await settle { await reported.contains(tab.id, .waiting) }
        #expect(await reported.contains(tab.id, .opened))

        let firstAllow = ask.request.options.first { $0.isAllow }
        let allow = try #require(firstAllow)
        let beforeAllow = await reported.count(tab.id)
        store.respond(to: ask.request, option: allow)
        // The allowed turn runs to its end. Read by its id, not as the last turn: the open chat starts
        // a turn by itself 0.1 to 0.3 s after one ends (the fake's auto turns), and that one may ask
        // again; a loaded runner read the chat after it had (T38: the next turn's ask, still running).
        await settle { store.turns.first { $0.id == asking }.map { $0.status != .running } ?? false }
        #expect(store.turns.first { $0.id == asking }?.status == .completed)
        #expect(store.pendingPermission?.request.id != ask.request.id, "the answered ask still shows")
        // The allowed turn's end moves the row to idle. Not "idle is the last report": an opened chat runs
        // turns by itself 0.1 to 0.3 s later (`opened`'s auto turns), and one that asks parks at waiting, so
        // a poll that missed the idle window on a busy host never saw it again.
        await settle { await reported.contains(tab.id, .idle, after: beforeAllow) }
        #expect(await reported.contains(tab.id, .idle, after: beforeAllow))
        withExtendedLifetime(hub) {}
    }

    /// A message from the chat runs a Codex turn and the prompt's reply comes when it ends, as
    /// acpmux answers `session/prompt`.
    @Test func aSentMessageRunsATurn() async throws {
        let mac = StressCodexMac(turns: StressCodexMac.turns(StressCodexTurns.document).filter { !$0.asks },
                                 recordedCwd: StressCodexTurns.document["cwd"]?.stringValue ?? "", speed: 40)
        let rows = Self.rows(2, waiting: false)
        await mac.setSessions(rows)
        let hub = AcpmuxHub()
        await hub.bind(mac.channel())
        let tab = rows[1].tabs[0]
        let summary = AgentSessionSummary(id: tab.id, name: tab.title, harness: "codex", agentName: "Codex",
                                          cwd: rows[1].directory, workspaceTitle: rows[1].title, macName: "Mac Studio")
        let store = AgentChatStore(source: hub.source(sessionID: try #require(StressMockPlan.sessionID(forTab: tab.id)), summary: summary))
        await settle { store.turns.count >= 2 }
        store.send(prompt: "Add a retry to the uploader")
        await settle { store.turns.contains { $0.prompt == "Add a retry to the uploader" && $0.status != .running } }
        let turn = try #require(store.turns.first { $0.prompt == "Add a retry to the uploader" })
        #expect(turn.status != .running)
        #expect(!turn.items.isEmpty)
        #expect(store.returnedDraft == nil)
        withExtendedLifetime(hub) {}
    }

    // MARK: No GUI code knows the stress path

    /// The files that may name the stress path: the peer and its recording, the plan and fleet that
    /// seed the list, its Developer switch and control, the Workspaces volatility bench that measures
    /// the fleet's rows (DEBUG only, #74516), and the launch hooks (`ShellView` since the split layout,
    /// #73971). The chat scroll bench (DEBUG only, #74802) may name it in its comments, and its launch
    /// hook only on its one line. The rest and chat-open launch benches (DEBUG only, whole file, #81704)
    /// may name it. Nothing that draws a chat, a list row or the Feed is among them.
    static let stressFiles: [String: [String]] = [
        "CmuxMobileLive/StressCodexMac.swift": [],
        "CmuxMobileLive/StressCodexTurns.swift": [],
        "CmuxMobileModel/StressMockPlan.swift": [],
        "CmuxMobileModel/StressMockFleet.swift": [],
        "CmuxMobileModel/DevSwitches/DevSwitch+StressMockAgents.swift": [],
        "CmuxMobileSettings/StressMockSection.swift": [],
        "CmuxMobileShell/WorkspacesVolatilityRig.swift": [],
        // DEBUG-only launch benches that measure the seeded fleet (#81704); see `debugOnlyBenches`.
        "CmuxMobileShell/RestBench.swift": [],
        "CmuxMobileShell/ChatOpenBenchLaunch.swift": [],
        // Hooks: only these lines (comment lines are not checked).
        "CmuxMobileShell/ChatBenchLaunch.swift": ["if StressCodexLink.isReady, !waitsForList || StressCodexLink.isListed, let workspace = shell.store.workspaces.first(where: { StressMockPlan.isSeeded($0.id) })"],
        // Comments only: the chat scroll bench names the stress Mac's stream in its docs, never in code.
        "CmuxMobileAgentChat/ChatScrollBench.swift": ["(comments only)"],
        "CmuxMobileShell/ShellView.swift": ["StressCodexLink.install()", "StressMockFleet.shared.seedFromEnvironment(into: shell.store)"],
        "CmuxMobileSettings/SettingsScreen.swift": ["StressMockFleet.switchName", "StressMockSection(store: store)"],
    ]
    /// Benches let in whole only because none of their code ships: each must open with
    /// `#if DEBUG` and close with `#endif`, so a release build holds nothing of them.
    static let debugOnlyBenches = ["CmuxMobileShell/RestBench.swift", "CmuxMobileShell/ChatOpenBenchLaunch.swift"]
    static let stressNames = ["StressCodex", "StressMock", "MockCodex", "HarnessName", "codex-mock", "Codex (mock)", "stress.mockAgents"]

    @Test func noGUICodeNamesTheStressPathOrBranchesOnAMockHarness() throws {
        let kit = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let roots = [kit.appendingPathComponent("Sources"), kit.deletingLastPathComponent().appendingPathComponent("App")]
        var files = 0
        var problems: [String] = []
        let mockHarness = try Regex(#"harness[^\n]{0,40}(==|!=|hasSuffix|contains|hasPrefix)[^\n]{0,20}"[^"\n]*mock"#)
        for root in roots {
            guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walk where url.pathExtension == "swift" {
                files += 1
                let text = try String(contentsOf: url, encoding: .utf8)
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                if text.contains(mockHarness) { problems.append("\(relative): branches on a mock harness") }
                let named = text.split(separator: "\n").filter { line in Self.stressNames.contains { line.contains($0) } }
                guard !named.isEmpty else { continue }
                guard let allowed = Self.stressFiles[relative] else {
                    problems.append("\(relative): names the stress path (\(named.first!.trimmingCharacters(in: .whitespaces)))")
                    continue
                }
                if Self.debugOnlyBenches.contains(relative) {
                    let code = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("//") }
                    if code.first?.hasPrefix("#if DEBUG") != true || code.last != "#endif" || code.filter({ $0.hasPrefix("#if") }).count != 1
                        || code.contains(where: { $0.hasPrefix("#else") || $0.hasPrefix("#elseif") }) {
                        problems.append("\(relative): a bench that names the stress path must be DEBUG only, whole file")
                    }
                }
                guard !allowed.isEmpty else { continue }
                for line in named where !line.hasPrefix("//") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                    && !allowed.contains(where: { line.contains($0) }) {
                    problems.append("\(relative): more than its hook: \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(files > 200, "the sources were read (\(files) files under \(kit.path))")
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }
}

/// What the peer told the fleet, per tab.
actor Reported {
    private var seen: [String: [StressCodexMac.Activity]] = [:]
    func add(_ tab: String, _ activity: StressCodexMac.Activity) { seen[tab, default: []].append(activity) }
    func contains(_ tab: String, _ activity: StressCodexMac.Activity) -> Bool { seen[tab]?.contains(activity) == true }
    func count(_ tab: String) -> Int { seen[tab]?.count ?? 0 }
    /// Whether `activity` was reported for `tab` after its first `index` reports.
    func contains(_ tab: String, _ activity: StressCodexMac.Activity, after index: Int) -> Bool {
        (seen[tab] ?? []).dropFirst(index).contains(activity)
    }
}
