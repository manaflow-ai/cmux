@testable import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-04: "at the moment I can't see the model / effort / etc picker in the composer bar
/// unless I send a message first in GUI chat for agents on iOS. resolve this so that it shows even
/// when the GUI tab is empty", then "make sure all the real picker values are fetched from the Mac
/// beforehand".
///
/// An agent tab no one sent a message in has no acpmux session, so no `_acpmux/attach` ever told
/// its chat a model, mode or effort, and the composer drew no picker. Its chat now reads the
/// Mac's own catalog for the tab's harness (`_acpmux/harnesses`, `_acpmux/models`, here the real
/// replies of a Mac in ``MacCatalogFixture``): the picker shows those values, says it loads until
/// the Mac answered, shows the last kept values at once, and the first message starts the chat
/// with what was picked.
@MainActor
@Suite struct EmptyChatPickerTests {
    // MARK: The Mac's catalog

    static func macCatalog() throws -> AgentCatalog {
        let reply = try JSONDecoder().decode(JSONValue.self, from: Data(MacCatalogFixture.json.utf8))
        return AgentCatalog(harnesses: try #require(reply["harnesses"]), models: reply["models"])
    }

    /// The raw `_acpmux/models` row of `harness`: what the Mac reported, to compare the screen with.
    static func reportedModels(_ harness: String) throws -> (models: [JSONValue], top: [String]?) {
        let reply = try JSONDecoder().decode(JSONValue.self, from: Data(MacCatalogFixture.json.utf8))
        let row = try #require(reply["models"]?["harnesses"]?.arrayValue?.first { $0["harness"]?.stringValue == harness })
        return (row["models"]?.arrayValue ?? [], row["topModels"]?.arrayValue?.compactMap(\.stringValue))
    }

    static func reportedHarness(_ harness: String) throws -> JSONValue {
        let reply = try JSONDecoder().decode(JSONValue.self, from: Data(MacCatalogFixture.json.utf8))
        return try #require(reply["harnesses"]?["harnesses"]?[harness])
    }

    // MARK: A scripted Mac

    /// The bound session's source: what the first message and later picks reach.
    @MainActor
    final class SessionSink: AgentSessionSource {
        let summary: AgentSessionSummary
        var sent: [AgentClientIntent] = []
        init(summary: AgentSessionSummary) { self.summary = summary }
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) { sent.append(intent) }
    }

    /// The Mac: the catalog it answers (after `answerGate` opens, when set), and the start each
    /// first message asked for.
    @MainActor
    final class Mac {
        var catalog: AgentCatalog?
        var kept: AgentCatalog?
        var holdAnswer = false
        var answerGate: CheckedContinuation<Void, Never>?
        var starts: [AgentChatStart] = []
        var reads = 0
        let sink: SessionSink

        init(catalog: AgentCatalog?, kept: AgentCatalog? = nil, harness: String) {
            self.catalog = catalog
            self.kept = kept
            sink = SessionSink(summary: EmptyChatPickerTests.summary(harness))
        }

        func hooks(harness: String?) -> StartOnSendAgentSource.Hooks {
            StartOnSendAgentSource.Hooks(
                startWith: { [self] _, start in
                    starts.append(start)
                    return .bound(session: "sess-1")
                },
                sessionSource: { [self] _ in sink },
                waitForMac: { true },
                choices: { [self] in
                    reads += 1
                    let shown = kept.flatMap { AgentNewChatChoices(catalog: $0, harness: harness) }
                    let (answers, continuation) = AsyncStream<AgentNewChatChoices?>.makeStream()
                    Task { @MainActor [self] in
                        if holdAnswer { await withCheckedContinuation { answerGate = $0 } }
                        continuation.yield(catalog.flatMap { AgentNewChatChoices(catalog: $0, harness: harness) })
                        continuation.finish()
                    }
                    return (kept: shown, answers: answers)
                })
        }

        func answer() {
            holdAnswer = false
            answerGate?.resume()
            answerGate = nil
        }
    }

    static func summary(_ harness: String) -> AgentSessionSummary {
        AgentSessionSummary(id: "s7", name: "New chat", harness: harness, agentName: AgentSessionSummary.displayName(harness: harness),
                            cwd: "/Users/me/app", workspaceTitle: "app", macName: "MacBook Pro", macID: "mac-1")
    }

    private func chat(_ mac: Mac, harness: String?) -> (StartOnSendAgentSource, AgentChatStore) {
        let source = StartOnSendAgentSource(summary: Self.summary(harness ?? "agent"), macName: "MacBook Pro", supported: true,
                                            hooks: mac.hooks(harness: harness))
        return (source, AgentChatStore(source: source))
    }

    private func prompt(_ text: String, _ id: String) -> AgentClientIntent {
        .prompt(text: text, attachments: [], steer: false, promptID: id, resend: false)
    }

    // MARK: The picker on an empty chat

    /// The bug: an empty chat's store held no model, mode or effort, so `hasPicker` was false.
    /// Now it holds the Mac's, before any message.
    @Test func anEmptyClaudeTabShowsTheMacsModelsEffortAndModesBeforeAnyMessage() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        let (_, store) = chat(mac, harness: "claude")
        try await waitUntil { !store.models.isEmpty }
        #expect(store.turns.isEmpty)
        #expect(store.isNewChat)
        #expect(!store.newChatPickerLoading)
        #expect(store.newChatHarness == "claude")
        // The values the Mac reported, and nothing of the phone's own.
        let (reported, top) = try Self.reportedModels("claude")
        let releases = reported.compactMap { $0["id"]?.stringValue }.filter { $0 != "default" && (top?.contains($0) ?? true) }
        #expect(Set(store.models.map(\.id)) == Set(releases))
        #expect(store.models.map(\.name).contains("Opus 5.5"))
        // The model and effort a new chat starts on, as the Mac says (`start`).
        let start = try Self.reportedHarness("claude")["start"]
        #expect(store.currentModelID == start?["model"]?.stringValue)
        #expect(store.effortOption?.currentValue == start?["effort"]?.stringValue)
        let opus = try #require(reported.first { $0["id"]?.stringValue == "claude-opus-5-5" })
        #expect(store.effortOption?.options.map(\.value) == opus["efforts"]?.arrayValue?.compactMap(\.stringValue))
        // Every mode the Mac reported, by the Mac's names (T45: everything allowed by default).
        #expect(store.modes.map(\.id) == ["auto", "default", "acceptEdits", "plan", "bypassPermissions"])
        #expect(store.modes.map(\.name) == ["Auto", "Manual", "Accept edits", "Plan", "Bypass permissions"])
    }

    /// Every harness of the Mac's catalog: its picker shows exactly the Mac's models (its current
    /// releases), its start model and effort, and each model's effort levels.
    @Test func everyHarnessShowsExactlyWhatTheMacReported() async throws {
        let catalog = try Self.macCatalog()
        for harness in ["claude", "codex", "cursor", "antigravity"] {
            let mac = Mac(catalog: catalog, harness: harness)
            let (_, store) = chat(mac, harness: harness)
            try await waitUntil { store.newChatHarness == harness }
            let (reported, top) = try Self.reportedModels(harness)
            let ids = reported.compactMap { $0["id"]?.stringValue }
            let releases = ids.filter { $0 != "default" && (top?.contains($0) ?? true) }
            #expect(Set(store.models.map(\.id)) == Set(releases.isEmpty ? ids : releases), "\(harness) models")
            // Every name on screen is the Mac's own name for it (short name, else name).
            for model in store.models {
                let row = try #require(reported.first { $0["id"]?.stringValue == model.id })
                #expect(model.name == row["shortName"]?.stringValue ?? row["name"]?.stringValue, "\(harness) \(model.id)")
            }
            let entry = try Self.reportedHarness(harness)
            if let startModel = entry["start"]?["model"]?.stringValue {
                #expect(store.currentModelID == startModel, "\(harness) start model")
            }
            let current = reported.first { $0["id"]?.stringValue == store.currentModelID }
            let levels = current?["efforts"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if levels.isEmpty {
                // No model levels: the harness's own effort option's, else none.
                let option = entry["reported"]?["configOptions"]?.arrayValue?.first {
                    $0["category"]?.stringValue == "thought_level" || ["effort", "reasoning_effort"].contains($0["id"]?.stringValue ?? "")
                }
                let values = option?["options"]?.arrayValue?.compactMap { $0["value"]?.stringValue } ?? []
                #expect((store.effortOption?.options.map(\.value) ?? []) == values, "\(harness) effort option")
            } else {
                #expect(store.effortOption?.options.map(\.value) == levels, "\(harness) effort levels")
            }
            if let startEffort = entry["start"]?["effort"]?.stringValue, levels.contains(startEffort) {
                #expect(store.effortOption?.currentValue == startEffort, "\(harness) start effort")
            }
            let modes = entry["reported"]?["modes"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
            #expect(store.modes.map(\.id) == modes, "\(harness) modes are every one the Mac reported")
        }
    }

    @Test func codexNamesItsReasoningEffortOptionAndTheMacsStartEffort() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "codex")
        let (_, store) = chat(mac, harness: "codex")
        try await waitUntil { store.currentModelID != nil }
        #expect(store.currentModelID == "gpt-6-astra")
        #expect(store.effortOption?.id == "reasoning_effort")
        #expect(store.effortOption?.currentValue == "xhigh")
        #expect(store.effortOption?.options.first { $0.value == "xhigh" }?.name == "Extra High")
        #expect(store.modes.map(\.id) == ["ask", "read-only", "agent", "agent-full-access"])
    }

    /// A tab that names no harness: the Mac's default agent (`defaultHarness`), as its start runs.
    @Test func aTabThatNamesNoAgentShowsTheMacsDefault() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        let (_, store) = chat(mac, harness: nil)
        try await waitUntil { store.newChatHarness != nil }
        #expect(store.newChatHarness == "claude")
        #expect(store.currentModelID == "claude-opus-5-5")
    }

    // MARK: Loading, kept values, a Mac that does not answer

    @Test func untilTheMacAnswersThePickerSaysItLoadsThenFills() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        mac.holdAnswer = true
        let (_, store) = chat(mac, harness: "claude")
        try await waitUntil { store.newChatPickerLoading }
        #expect(store.models.isEmpty)
        #expect(store.effortOption == nil)
        try await waitUntil { mac.answerGate != nil }
        mac.answer()
        try await waitUntil { !store.models.isEmpty }
        #expect(!store.newChatPickerLoading)
        #expect(store.currentModelID == "claude-opus-5-5")
    }

    /// The last catalog this phone kept for the Mac shows at once; the Mac's answer replaces it.
    @Test func keptValuesShowAtOnceAndTheMacsAnswerReplacesThem() async throws {
        let fresh = try Self.macCatalog()
        var old = fresh
        // What the Mac said last time: an older model list.
        if let index = old.harnesses.firstIndex(where: { $0.id == "claude" }) {
            old.harnesses[index].models = [AgentModelChoice(id: "claude-opus-5", name: "Opus 5", efforts: ["low", "high"])]
            old.harnesses[index].defaultModel = "claude-opus-5"
        }
        let mac = Mac(catalog: fresh, kept: old, harness: "claude")
        mac.holdAnswer = true
        let (_, store) = chat(mac, harness: "claude")
        // At once, from the kept copy: no loading state.
        try await waitUntil { store.currentModelID == "claude-opus-5" }
        #expect(!store.newChatPickerLoading)
        try await waitUntil { mac.answerGate != nil }
        mac.answer()
        try await waitUntil { store.currentModelID == "claude-opus-5-5" }
        #expect(store.models.map(\.id).contains("claude-fable-5-2"))
    }

    /// A Mac that never answers (offline, an old acpmux): no list of the phone's own; the picker
    /// stops loading and shows nothing.
    @Test func aMacThatDoesNotAnswerGivesNoMadeUpChoices() async throws {
        let mac = Mac(catalog: nil, harness: "claude")
        let (_, store) = chat(mac, harness: "claude")
        try await waitUntil { mac.reads == 1 }
        try await waitUntil { !store.newChatPickerLoading }
        #expect(store.models.isEmpty)
        #expect(store.currentModelID == nil)
        #expect(store.effortOption == nil)
        #expect(store.modes.isEmpty)
    }

    /// A harness the Mac does not list (a tab's agent removed on the Mac): no choices.
    @Test func aHarnessTheMacDoesNotListGivesNoChoices() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "gemini")
        let (_, store) = chat(mac, harness: "gemini")
        try await waitUntil { mac.reads == 1 }
        try await waitUntil { !store.newChatPickerLoading }
        #expect(store.models.isEmpty)
        #expect(store.newChatHarness == nil)
    }

    // MARK: A pick before the first message is what it runs with

    @Test func aModelAndEffortPickedBeforeTheFirstMessageAreWhatItStartsWith() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { !store.models.isEmpty }
        store.setModel("claude-sonnet-5-5")
        store.setConfig("effort", value: "high")
        // Shown at once, before anything is sent.
        try await waitUntil { store.currentModelID == "claude-sonnet-5-5" && store.effortOption?.currentValue == "high" }
        #expect(mac.starts.isEmpty)
        source.send(prompt("Fix the build", "p1"))
        try await waitUntil { mac.starts.count == 1 }
        #expect(mac.starts.first == AgentChatStart(harness: "claude", model: "claude-sonnet-5-5", effort: "high"))
        // The first message went to the chat that started with them.
        try await waitUntil { mac.sink.sent.contains { if case .prompt(_, _, _, "p1", _) = $0 { true } else { false } } }
    }

    /// A new chat opens on the Mac's last New Tab picks (acpmux `lastPicks`): its agent, that agent's
    /// model and its permission mode show before any message. Nothing picked, the start carries no pick
    /// of the phone's (so a New Tab's own picks stand); the start fills them (`fillingMacsLastPicks`).
    @Test func aNewChatOpensOnTheMacsLastAgentModelAndMode() async throws {
        var catalog = try Self.macCatalog()
        catalog.lastPicks = AgentLastPicks(global: .init(harness: "codex", model: "gpt-6.2-sol"),
                                           modes: ["codex": "agent-full-access", "claude": "bypassPermissions"])
        let mac = Mac(catalog: catalog, harness: "codex")
        let (source, store) = chat(mac, harness: nil)
        try await waitUntil { store.newChatHarness != nil && !store.modes.isEmpty }
        #expect(store.newChatHarness == "codex")
        #expect(store.currentModelID == "gpt-6.2-sol")
        #expect(store.currentModeID == "agent-full-access")
        source.send(prompt("hi", "p1"))
        try await waitUntil { mac.starts.count == 1 }
        #expect(mac.starts.first == AgentChatStart())
    }

    /// An effort picked alone runs on the model the picker showed, the Mac's last one. The mode shown,
    /// the Mac's last, is not made a pick: the start fills it and sets it quietly, so a phone whose Full
    /// access is off gets no refusal notice for a mode the person never chose.
    @Test func anEffortPickedAloneKeepsTheMacsLastModelAndLeavesItsModeUnpicked() async throws {
        var catalog = try Self.macCatalog()
        catalog.lastPicks = AgentLastPicks(global: .init(harness: "claude", model: "claude-sonnet-5-5"),
                                           modes: ["claude": "bypassPermissions"])
        let mac = Mac(catalog: catalog, harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { store.currentModelID == "claude-sonnet-5-5" && !store.modes.isEmpty }
        store.setConfig("effort", value: "high")
        try await waitUntil { store.effortOption?.currentValue == "high" }
        source.send(prompt("go", "p1"))
        try await waitUntil { mac.starts.count == 1 }
        #expect(store.currentModeID == "bypassPermissions")
        #expect(mac.starts.first == AgentChatStart(harness: "claude", model: "claude-sonnet-5-5", effort: "high"))
    }

    /// A last pick the agent no longer offers (a model it dropped, a mode it does not report) is not shown.
    @Test func aLastPickTheAgentNoLongerOffersIsNotShown() async throws {
        var catalog = try Self.macCatalog()
        catalog.lastPicks = AgentLastPicks(global: .init(harness: "claude", model: "claude-retired-1"),
                                           modes: ["claude": "no-such-mode"])
        let mac = Mac(catalog: catalog, harness: "claude")
        let (_, store) = chat(mac, harness: nil)
        try await waitUntil { store.newChatHarness != nil && !store.modes.isEmpty }
        // What the same Mac shows with no last picks at all.
        let (_, plain) = chat(Mac(catalog: try Self.macCatalog(), harness: "claude"), harness: nil)
        try await waitUntil { plain.newChatHarness != nil && !plain.modes.isEmpty }
        #expect(store.currentModelID == "claude-opus-5-5")
        #expect(store.currentModeID == plain.currentModeID)
    }

    @Test func nothingPickedStartsTheMacsOwnWay() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { !store.models.isEmpty }
        source.send(prompt("hi", "p1"))
        try await waitUntil { mac.starts.count == 1 }
        // Nothing of the phone's: the Mac's start defaults decide, as before this change.
        #expect(mac.starts.first == AgentChatStart())
    }

    /// A model picked alone keeps the effort the picker showed for it; one that lacks that level
    /// gets its own default.
    @Test func aModelPickedAloneStartsWithTheEffortThePickerShowed() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "codex")
        let (source, store) = chat(mac, harness: "codex")
        try await waitUntil { !store.models.isEmpty }
        store.setModel("gpt-6-luna")
        // Luna takes no `ultra`; the Mac's start effort `xhigh` it takes.
        try await waitUntil { store.currentModelID == "gpt-6-luna" }
        #expect(store.effortOption?.options.map(\.value) == ["low", "medium", "high", "xhigh", "max"])
        #expect(store.effortOption?.currentValue == "xhigh")
        source.send(prompt("go", "p1"))
        try await waitUntil { mac.starts.count == 1 }
        #expect(mac.starts.first == AgentChatStart(harness: "codex", model: "gpt-6-luna", effort: "xhigh"))
    }

    @Test func aModePickedBeforeTheFirstMessageGoesWithTheStart() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { !store.modes.isEmpty }
        store.setMode("plan")
        try await waitUntil { store.currentModeID == "plan" }
        source.send(prompt("plan it", "p1"))
        try await waitUntil { mac.starts.count == 1 }
        #expect(mac.starts.first?.mode == "plan")
        #expect(mac.starts.first?.harness == "claude")
    }

    /// T45 (Aziz: "Everything should be allowed by default."): a new chat offers Bypass
    /// permissions with no phone-side setting, and the pick goes with the start.
    @Test func bypassPermissionsIsOfferedAndGoesWithTheStart() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { !store.modes.isEmpty }
        #expect(store.modes.map(\.id).contains("bypassPermissions"))
        #expect(store.modes.map(\.id).contains("acceptEdits"))
        #expect(store.modes.map(\.id).contains("auto"))
        store.setMode("bypassPermissions")
        try await waitUntil { store.currentModeID == "bypassPermissions" }
        source.send(prompt("go", "p1"))
        try await waitUntil { mac.starts.count == 1 }
        #expect(mac.starts.first?.mode == "bypassPermissions")
    }

    /// A pick while the start runs goes to the started chat after its first message.
    @Test func aPickWhileItStartsReachesTheStartedChat() async throws {
        let mac = Mac(catalog: try Self.macCatalog(), harness: "claude")
        let (source, store) = chat(mac, harness: "claude")
        try await waitUntil { !store.models.isEmpty }
        source.send(prompt("one", "p1"))
        store.setConfig("effort", value: "max")
        try await waitUntil { mac.sink.sent.count >= 2 }
        #expect(mac.sink.sent.contains(.setConfigOption(id: "effort", value: "max")))
    }

    // MARK: The phone's New Tab (a tab opened here before its Mac made it)

    @Test func aTabOpenedHereShowsTheMacsChoicesAndHandsItsPicksOver() async throws {
        let catalog = try Self.macCatalog()
        let read: NewChatPicker.Read = {
            let answers = AsyncStream<AgentNewChatChoices?> { continuation in
                continuation.yield(AgentNewChatChoices(catalog: catalog, harness: "claude"))
                continuation.finish()
            }
            return (kept: nil, answers: answers)
        }
        let picker = NewChatPicker(read: read)
        let source = PendingTabAgentSource(summary: Self.summary("claude"), picker: picker)
        let store = AgentChatStore(source: source)
        try await waitUntil { !store.models.isEmpty }
        #expect(store.currentModelID == "claude-opus-5-5")
        store.setModel("claude-haiku-5-5")
        store.setConfig("effort", value: "low")
        try await waitUntil { store.currentModelID == "claude-haiku-5-5" }
        // Nothing queued: a pick is not a message.
        #expect(store.queue.isEmpty)
        #expect(picker.pickIntents == [.setModel("claude-haiku-5-5"), .setConfigOption(id: "effort", value: "low")])
    }

    // MARK: The start's params

    @Test func theComposersPicksGoOverANewTabsAndNothingPickedKeepsIt() {
        let tab = AgentChatStart(harness: "claude", model: "claude-opus-5-5", effort: "medium")
        #expect(LiveWorkspaceCreationBackend.merged(AgentChatStart(), over: tab) == tab)
        #expect(LiveWorkspaceCreationBackend.merged(AgentChatStart(), over: nil) == nil)
        let picked = AgentChatStart(harness: "claude", model: "claude-sonnet-5-5", effort: "high")
        #expect(LiveWorkspaceCreationBackend.merged(picked, over: tab) == picked)
        // Another harness than the tab's: the tab's model was that harness's.
        let codex = AgentChatStart(harness: "codex", effort: "low")
        #expect(LiveWorkspaceCreationBackend.merged(codex, over: tab) == AgentChatStart(harness: "codex", effort: "low"))
        let params = LiveWorkspaceCreationBackend.appTabStartParams(surface: 7, harness: picked.harness, model: picked.model, cwd: "/Users/me/app")
        #expect(params["harness"] as? String == "claude")
        #expect(params["model"] as? String == "claude-sonnet-5-5")
    }

    /// An app tab's chat starts in the person's own start mode: a picked mode is set even when it
    /// is the harness's first, and a Codex effort goes to its own option.
    @Test func theStartSettingsOfAnAppTabSetThePickedEffortAndMode() async throws {
        let catalog = try Self.macCatalog()
        let claude = try #require(catalog.harness("claude"))
        let sent = Sent()
        await LiveWorkspaceCreationBackend.applyStartSettings(
            AgentChatStart(harness: "claude", model: "claude-opus-5-5", effort: "high", mode: "default"),
            to: "s1", choice: claude) { try await sent.send($0, $1) }
        let calls = await sent.calls
        #expect(calls.map(\.0) == ["session/set_config_option", "session/set_mode"])
        #expect(calls.first?.1["configId"]?.stringValue == "effort")
        #expect(calls.first?.1["value"]?.stringValue == "high")
        #expect(calls.last?.1["modeId"]?.stringValue == "default")
        let codex = try #require(catalog.harness("codex"))
        let codexSent = Sent()
        await LiveWorkspaceCreationBackend.applyStartSettings(AgentChatStart(harness: "codex", effort: "ultra"), to: "s2",
                                                              choice: codex) { try await codexSent.send($0, $1) }
        #expect(await codexSent.calls.first?.1["configId"]?.stringValue == "reasoning_effort")
    }

    actor Sent {
        var calls: [(String, JSONValue)] = []
        func send(_ method: String, _ params: JSONValue) { calls.append((method, params)) }
    }
}

/// The last catalog each Mac reported, kept per account and Mac on disk.
@MainActor
@Suite struct AgentCatalogCacheTests {
    @Test func aCatalogIsKeptPerAccountAndMacAndReadBackFromDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try EmptyChatPickerTests.macCatalog()
        let cache = AgentCatalogCache(directory: directory)
        cache.save(catalog, account: "user-1", mac: "mac-1")
        #expect(cache.entry(account: "user-1", mac: "mac-1")?.catalog == catalog)
        #expect(cache.entry(account: "user-1", mac: "mac-2") == nil)
        #expect(cache.entry(account: "user-2", mac: "mac-1") == nil)
        // A later launch reads it from disk.
        let file = directory.appendingPathComponent(AgentCatalogCache.key(account: "user-1", mac: "mac-1") + ".json")
        try await waitUntil("the catalog written to disk") { FileManager.default.fileExists(atPath: file.path) }
        let relaunched = AgentCatalogCache(directory: directory)
        #expect(relaunched.entry(account: "user-1", mac: "mac-1")?.catalog == catalog)
        // Sign-out: nothing stays.
        relaunched.removeAll()
        #expect(AgentCatalogCache(directory: directory).entry(account: "user-1", mac: "mac-1") == nil)
    }
}
