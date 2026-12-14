#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextWorkspaceNaming
import CmuxNextSettings
import CmuxNextScreenshots
import CmuxNextControl

/// Describes the named DEBUG scenes available to the deterministic capture route.
struct CaptureSceneDefinition: Sendable {
    let name: String
    let description: String
}

/// Applies a real fixture scene and writes a window snapshot after display frames settle.
@MainActor
final class CaptureSceneRegistry {
    let services: AppServices
    let frames = BenchFrames()
    /// The tab `home-chief` reported as waiting, put back to idle after its snapshot.
    var blockedTerminal: String?
    /// The terminals `home-chief` opened, closed after its snapshot.
    var openedTerminals: [String] = []

    /// Creates a registry bound to the running app services.
    init(services: AppServices) {
        self.services = services
    }

    /// The stable scene names exposed to capture scripts and CI.
    func list() -> CmuxNextSettings.JSONValue {
        .array(Self.definitions.map { definition in
            .object(["name": .string(definition.name), "description": .string(definition.description)])
        })
    }

    /// Seeds one dense real scene, waits for the agent page to paint, and snapshots the app window.
    func render(_ params: [String: CmuxNextSettings.JSONValue]) async -> CmuxNextSettings.JSONValue {
        let name = params["scene"]?.stringValue ?? "main-showcase"
        let spacesCleanupErrors = await endSpacesSwitcher()
        if !spacesCleanupErrors.isEmpty {
            return .object(["error": .string("previous spaces-switcher fixture cleanup failed"),
                            "cleanup_errors": .array(spacesCleanupErrors.map(CmuxNextSettings.JSONValue.string))])
        }
        guard let definition = Self.definitions.first(where: { $0.name == name }) else {
            return .object([
                "error": .string("unknown scene"),
                "scene": .string(name),
                "available": list(),
            ])
        }
        guard services.environment.showcase else {
            return .object([
                "error": .string("launch with --showcase to enable deterministic scenes"),
                "scene": .string(name),
            ])
        }
        guard let targetWindow = services.windows.active ?? services.windows.controllers.first,
              targetWindow.window != nil else {
            return .object(["error": .string("no app window is ready"), "scene": .string(name)])
        }
        let targetWindowID = targetWindow.state.id
        if definition.name == Self.workspaceAutoNameScene {
            return await renderWorkspaceAutoName(params, definition: definition, windowID: targetWindowID)
        }
        if definition.name.hasPrefix("permission-feed-peer") { return await renderPermissionFeedPeer(params, scene: definition.name, windowID: targetWindowID) }
        if definition.name == Self.sessionInfoNativeScene { AgentPaneSessionInfoDebugState.widenCaptureWindow(targetWindow.window) }
        if definition.name == "spaces-switcher" {
            return await renderSpacesSwitcher(params, original: targetWindow)
        }

        // Every scene starts from the same dense production fixture. Scene-specific controls below
        // then make the named capture visibly different while preserving real app ownership.
        let seed = DebugShowcase.seed(["focus": .bool(true), "dense": .bool(true), "scene": .string(definition.name)], services: services)
        guard case .object(let seedReport) = seed, seedReport["seeded"]?.boolValue == true else {
            return .object(["error": .string("showcase fixture did not seed"), "scene": .string(definition.name)])
        }
        let start = ContinuousClock.now
        frames.start()
        let settled = await frames.settled(
            until: { [self] in
                // Workspace creation and agent-tab insertion are asynchronous production paths.
                // A display frame alone is not evidence that the fixture is visible.
                self.services.showcase.workspaces.count >= 3
                    && self.services.windows.registry.members(of: targetWindowID).count >= 3
                    && self.services.windows.controller(for: targetWindowID)?.sidebar.model.sections.flatMap(\.workspaces).contains { !$0.rowState.isPending } == true
                    && self.services.showcase.agentTabs.values.contains {
                    self.services.agentTabs.existingView($0)?.debugCaptureState.ready == true
                }
            },
            start: start,
            window: 100,
            // A cold launch starts Chromium for the agent page; that start may take up to the page's
            // Chromium deadline (8 s) before WebKit takes over and loads. The route's own 30 s
            // deadline still leaves room for seeding, readiness and the snapshot after this.
            deadline: 20_000,
        )
        let frameStats = frames.stop()
        guard settled != nil else {
            return .object([
                "error": .string("scene did not settle before deadline"),
                "scene": .string(definition.name),
                "frames": frameStats,
                "workspaces": .number(Double(services.showcase.workspaces.count)),
                "daemon_workspaces": .number(Double(services.daemon.store.workspaces.count)),
                "window_workspaces": .number(Double(services.windows.registry.members(of: targetWindowID).count)),
                "agent_tabs": .number(Double(services.showcase.agentTabs.count)),
                "agent_pages": .array(services.showcase.agentTabs.values.map {
                    .string(services.agentTabs.existingView($0)?.debugCaptureState.diagnostic ?? "no view")
                }),
            ])
        }
        let fixture = definition.name.hasPrefix("annotation") ? definition.name : "worked-turn"
        let turn = await DebugAgentPane.handle(["action": .string("seed_rows"), "fixture": .string(fixture)], services)
        guard case .object(let turnReport) = turn,
              (turnReport["rows"]?.intValue ?? 0) > 0 else {
            return .object(["error": .string("worked agent turn did not seed"), "scene": .string(definition.name), "turn": turn])
        }

        // Home is native: it settles on its own conditions, and neither the
        // agent pane's readiness nor its web view is part of its picture.
        let isHome = [Self.homeChiefScene, Self.homeChiefLongDraftScene].contains(definition.name) || Self.profileScenes[definition.name] != nil
        let readiness = await DebugAgentPane.handle(["action": .string("readiness")], services)
        guard isHome || readinessIsComplete(readiness) else {
            return .object([
                "error": .string("agent pane is blank or composer is hidden"),
                "scene": .string(definition.name), "readiness": readiness, "turn": turn,
            ])
        }

        let sceneAction = await applySceneAction(definition.name)
        let actionReadiness = isHome
            ? await showHomeChief(windowID: targetWindowID, longDraft: definition.name == Self.homeChiefLongDraftScene, profile: Self.profileScenes[definition.name]) : await waitForSceneAnimation()
        guard case .object(let actionReadinessReport) = actionReadiness,
              actionReadinessReport["error"] == nil,
              isHome || actionReadinessReport["animations_pending"]?.boolValue == false else {
            return .object(["error": .string(isHome ? "Home scene did not settle" : "scene popover did not become opaque before capture"),
                            "scene": .string(definition.name), "readiness": actionReadiness,
                            "scene_action": sceneAction])
        }
        var nativeSessionInfo: CmuxNextSettings.JSONValue = .null
        if definition.name == Self.sessionInfoNativeScene {
            let native = await nativeSessionInfoReadiness(windowID: targetWindowID)
            guard native.ready else {
                return .object([
                    "error": .string("native Session Info did not settle"),
                    "scene": .string(definition.name), "readiness": readiness,
                    "action_readiness": actionReadiness, "scene_action": sceneAction,
                    "native_session_info": native.report,
                ])
            }
            nativeSessionInfo = native.report
        }
        var snapshotParams = params
        snapshotParams["window"] = .string(targetWindowID)
        let snapshot = await DebugWindowSnapshot.captureAsync(snapshotParams, services: services)
        let click = isHome ? await clickHomeAgent(params, windowID: targetWindowID) : nil
        if isHome { clearShowcaseAgent(windowID: targetWindowID) }
        guard case .object(var result) = snapshot else { return snapshot }
        result["click"] = click
        guard isHome || Self.pageComposited(result) else {
            return .object([
                "error": .string("agent page was not composited"),
                "scene": .string(definition.name), "readiness": readiness, "snapshot": snapshot,
            ])
        }
        result["scene"] = .string(definition.name)
        result["description"] = .string(definition.description)
        result["settled_ms"] = settled.map(CmuxNextSettings.JSONValue.number) ?? .null
        result["frames"] = frameStats
        result["workspaces"] = .number(Double(services.showcase.workspaces.count))
        result["daemon_workspaces"] = .number(Double(services.daemon.store.workspaces.count))
        result["window_workspaces"] = .number(Double(services.windows.registry.members(of: targetWindowID).count))
        result["agent_tabs"] = .number(Double(services.showcase.agentTabs.count))
        result["turn"] = turn
        result["readiness"] = readiness
        result["action_readiness"] = actionReadiness
        result["scene_action"] = sceneAction
        if definition.name == Self.sessionInfoNativeScene { result["native_session_info"] = nativeSessionInfo }
        if definition.name == "hints-cmd-held" || definition.name == "hints-ctrl-held" {
            _ = await DebugShortcutHintControl().handle(["modifier": .string("release")], services: services)
        }
        return .object(result)
    }

    private func applySceneAction(_ name: String) async -> CmuxNextSettings.JSONValue {
        // Keep each scene independent when render-scenes.sh reuses one app.
        // The tile scene opts into the real tray look; the other scenes use the
        // ordinary quiet rows so a previous scene cannot leak its appearance.
        _ = DebugTunables.handle(["action": .string("set"), "key": .string("sidebar.sections.look"),
                                   "value": .string(name == "sidebar-tiles" ? "tray" : "quiet")], services: services)
        _ = await DebugAgentPane.handle(["action": .string("close_menus")], services)
        // A capture process reuses one app for multiple scenes. Clear the native override before
        // every scene so a native still cannot leak into legacy scenes; the native scene opts in
        // explicitly below, while a future shipped default remains authoritative after reset.
        _ = DebugTunables.handle(["action": .string("set"), "key": .string("agent.sessionInfo.native"), "value": .null], services: services)
        switch name {
        case "composer":
            return await DebugAgentPane.handle(["action": .string("open_menu"), "label": .string("Model")], services)
        case "sidebar-tiles":
            services.windows.active?.sidebar.restore(width: 300, hidden: false)
            return .object(["sidebar": .string("shown"), "width": .number(300)])
        case "settings":
            return await DebugAgentPane.handle(["action": .string("open_menu"), "label": .string("Effort")], services)
        case "history-narrow":
            return await DebugAgentPane.handle(["action": .string("open_changes")], services)
        case Self.sessionInfoNativeScene:
            let native = DebugTunables.handle(["action": .string("set"), "key": .string("agent.sessionInfo.native"),
                                                "value": .bool(true)], services: services)
            let click = { [services] in await DebugAgentPane.handle(["action": .string("click"), "text": .string("Session Info")], services) }
            guard case .success((let pane, let view)) = DebugAgentPane.agentPane([:], services: services) else {
                return .object(["native": native, "click": await click()])
            }
            return .object(["native": native, "click": await view.debugOpenSessionInfo(pane: pane, click: click)])
        case "hints-cmd-held":
            let hint = await DebugShortcutHintControl().handle(["modifier": .string("cmd")], services: services)
            let menu = await DebugAgentPane.handle(["action": .string("open_menu"), "label": .string("Mode")], services)
            return .object(["hint": hint, "menu": menu])
        case "hints-ctrl-held":
            let hint = await DebugShortcutHintControl().handle(["modifier": .string("ctrl")], services: services)
            let menu = await DebugAgentPane.handle(["action": .string("open_menu"), "label": .string("Model")], services)
            return .object(["hint": hint, "menu": menu])
        case "annotation-single-hover":
            return await DebugAgentPane.handle(["action": .string("hover"),
                                                "selector": .string(".cv-user__annotations .cv-annotation-chip__main")], services)
        default:
            return .object(["scene": .string(name)])
        }
    }

    /// The agent pane drew the worked turn and shows its composer.
    /// Whether `snapshot` (``DebugWindowSnapshot/captureAsync(_:services:)``) drew a page image:
    /// a WebKit web view or a Chromium page. The agent chat shows on either engine
    /// (`agent.chromium`, on by default, puts it in Chromium when `browser.defaultEngine` is
    /// Chromium; WebKit otherwise or after a Chromium fallback), so counting only WebKit refused
    /// every Chromium agent page. The snapshot does not say which page is the agent's; the
    /// readiness check before it already proved the agent page has a transcript and a composer,
    /// so this only refuses a still in which no page drew at all.
    static func pageComposited(_ snapshot: [String: CmuxNextSettings.JSONValue]) -> Bool {
        (snapshot["webviews_composited"]?.intValue ?? 0) + (snapshot["chromium_pages_composited"]?.intValue ?? 0) > 0
    }

    private func readinessIsComplete(_ readiness: CmuxNextSettings.JSONValue) -> Bool {
        guard case .object(let report) = readiness else { return false }
        return (report["body_text_length"]?.intValue ?? 0) > 0 && (report["transcript_rows"]?.intValue ?? 0) > 0
            && report["composer_visible"]?.boolValue == true
    }

    private func waitForSceneAnimation() async -> CmuxNextSettings.JSONValue {
        await DebugAgentPane.handle(["action": .string("readiness"), "wait_animations": .bool(true)], services)
    }

    private static let definitions: [CaptureSceneDefinition] = [
        CaptureSceneDefinition(name: "main-showcase", description: "Main window with the real showcase fixture."),
        CaptureSceneDefinition(name: "composer", description: "Agent composer fixture with the real context controls."),
        CaptureSceneDefinition(name: "sidebar-tiles", description: "Showcase rail and workspace tiles."),
        CaptureSceneDefinition(name: "spaces-switcher", description: "Space switcher showing the Space open in a second window."),
        CaptureSceneDefinition(name: "settings", description: "Showcase window with the settings destination available."),
        CaptureSceneDefinition(name: "history-narrow", description: "Narrow history destination fixture."),
        CaptureSceneDefinition(name: "session-info-native", // literal: cmux-ci capture greps for it
                               description: "Native Session Info open on a dense agent chat, full length below the header."),
        CaptureSceneDefinition(name: "hints-cmd-held", description: "Command modifier hint destination."),
        CaptureSceneDefinition(name: "hints-ctrl-held", description: "Control modifier hint destination."),
        CaptureSceneDefinition(name: "annotations-numbered", description: "Three single annotations with running numbers 1, 2 and 3."),
        CaptureSceneDefinition(name: "annotations-reset", description: "Cited annotations reset the next annotation's number to 1."),
        CaptureSceneDefinition(name: "annotation-single-hover", description: "A single annotation hover card without a large number badge."),
        CaptureSceneDefinition(name: "workspace-auto-name",
                               description: "A real agent chat changes a daemon-owned workspace from its first auto name to its generated title."),
        CaptureSceneDefinition(name: homeChiefScene,
                               description: "Home's empty Chief conversation listing the showcase agents and terminal agents waiting, failed, done and working; click_agent N clicks row N (from 0) and reports the focused tab, click_path snapshots after it."),
        CaptureSceneDefinition(name: "permission-feed-peer", description: "Chief Home's Needs you lists a peer's prompt the feed bridge found at recovery. Regression: before #41240 the bridge reads the peer's prompts by its raw id and finds none."),
        CaptureSceneDefinition(name: "permission-feed-peer-resolved", description: "permission-feed-peer, then the prompt is answered elsewhere: the bridge withdraws it. Regression: cfcd0c55d64f (#41240's head) keeps it; #41295 withdraws it."),
        CaptureSceneDefinition(name: "home-chief-long-draft",
                               description: "The home-chief scene with a long draft that grows the field up into the first-run panel; the panel drops what does not fit and nothing it shows runs under the field."),
        CaptureSceneDefinition(name: "home-chief-profile-details", description: "The home-chief scene with the Chief's profile open on Details."),
        CaptureSceneDefinition(name: "home-chief-profile-computer", description: "The home-chief scene with the Chief's profile open on its Computer tab."),
    ]
}

/// A real daemon workspace and agent tab for before/after auto-name captures.
extension CaptureSceneRegistry {
    static let workspaceAutoNameScene = "workspace-auto-name"
    private static let autoNameSession = "mock-session"
    private static let firstAutoName = "First chat title"
    private static let generatedAutoName = "Updated chat title"
    private static let userWorkspaceName = "My workspace"
    private static let laterGeneratedName = "Later chat title"

    func renderWorkspaceAutoName(_ params: [String: CmuxNextSettings.JSONValue], definition: CaptureSceneDefinition,
                                 windowID: String) async -> CmuxNextSettings.JSONValue {
        guard let connection = services.daemon.connection,
              let controller = services.windows.controller(for: windowID) else {
            return .object(["error": .string("auto-name scene has no daemon or window"), "scene": .string(definition.name)])
        }
        let rule = WorkspaceAutoNameWiring(services: services).reader.rule
        guard rule.enabled, rule.variant == .persist else {
            return .object(["error": .string("auto-name capture requires enabled persisted naming"), "scene": .string(definition.name)])
        }
        let mode = params["mode"]?.stringValue ?? "default"
        guard mode == "default" || mode == "after_user_rename" else {
            return .object(["error": .string("unknown auto-name capture mode"), "scene": .string(definition.name), "mode": .string(mode)])
        }
        let keep = params["keep"]?.boolValue == true
        let expectedArgument = params["expected_name"]
        let expectedName = expectedArgument?.stringValue
        guard expectedArgument == nil || expectedName == Self.firstAutoName else {
            return .object(["error": .string("expected_name is only supported as First chat title for the before capture"),
                            "scene": .string(definition.name)])
        }
        var createdKey: WorkspaceKey?
        var addedFixtureHost: String?
        var cleaned = false
        func cleanup() async {
            guard let key = createdKey, !cleaned else { return }
            cleaned = true
            try? await WorkspaceClose.close(key, terminals: [], on: connection, reason: .sessionEnd)
            services.windows.claims.pending.removeValue(forKey: key.rawValue)
            services.windows.claims.quiet.remove(key.rawValue)
            services.windows.reconcileMembership()
            if let host = addedFixtureHost {
                AgentTurnStateStore.shared.mirroredHosts.remove(host)
            }
        }
        func failure(_ message: String) async -> CmuxNextSettings.JSONValue {
            await cleanup()
            return .object(["error": .string(message), "scene": .string(definition.name)])
        }
        do {
            let workspaceID = try await services.windows.createWorkspace(WorkspaceSpawn(newTabPage: true), on: services.daemon)
            let key = WorkspaceKey(rawValue: workspaceID)
            createdKey = key
            services.windows.claimNew(workspaceID: key.rawValue, window: windowID)
            guard let pane = await services.daemon.store.firstPane(mirroring: key),
                  let workspace = services.daemon.store.workspace(key: key) else {
                return await failure("auto-name workspace has no mirrored pane")
            }
            guard workspace.nameSource == .auto else {
                return await failure("auto-name workspace was not automatic")
            }
            _ = try await connection.renameWorkspace(key, to: Self.firstAutoName, source: .auto,
                                                      expectedNameRevision: workspace.nameRevision)
            let seeded = await autoNameSettled { workspace.name == Self.firstAutoName && workspace.nameSource == .auto }
            guard seeded.0 != nil else {
                return await failure("first automatic name did not mirror")
            }
            let firstRevision = workspace.nameRevision
            let pending = try services.agentTabs.open(in: pane.handle, of: services.daemon, session: Self.autoNameSession, linked: true)
            let created = try await pending.value()
            controller.state.selection.select(created.key, in: pane.id)
            _ = services.revealTab(created.key, intent: .focus)
            controller.sidebar.restore(width: 300, hidden: false)
            let sessionSettled = await autoNameSettled {
                workspace.screens.flatMap(\.panes).flatMap(\.tabs).first(where: { $0.id == created.key })?.agentSession?.session == Self.autoNameSession
            }
            guard sessionSettled.0 != nil,
                  let tabSession = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
                      .first(where: { $0.id == created.key })?.agentSession,
                  let fixtureSession = tabSession.session,
                  fixtureSession == Self.autoNameSession else {
                return await failure("auto-name agent tab did not resolve its mock session")
            }
            let host = tabSession.host
            let turns = AgentTurnStateStore.shared
            if host != turns.localHost && !turns.mirroredHosts.contains(host) {
                turns.mirroredHosts.insert(host)
                addedFixtureHost = host
            }
            // The fixture supplies an acpmux summary. Only the production namer may write its title.
            let summary: [String: Any] = ["sessionId": fixtureSession, "title": Self.generatedAutoName, "titleSource": "generated"]
            let title = AgentTurnStates.title(summary)
            let generatedTitle = AgentTurnStates.title(summary, includingPrompt: false)
            guard let generatedTitle, generatedTitle == Self.generatedAutoName else {
                return await failure("generated title fixture did not produce the expected literal title")
            }
            AgentTurnStateStore.shared.apply(session: fixtureSession, state: nil, lastMessage: nil, muted: false,
                                              title: title, generatedTitle: generatedTitle, detail: nil, recordsTimeline: false,
                                              source: "capture-scene")
            let expected = expectedName ?? Self.generatedAutoName
            let (settled, frameStats) = await autoNameSettled {
                self.autoNameReady(workspace: workspace, tabID: created.key, windowID: windowID, expected: expected)
            }
            var report: [String: CmuxNextSettings.JSONValue] = [
                "scene": .string(definition.name), "description": .string(definition.description),
                "workspace": .string(workspace.id), "tab": .string(created.key),
                "first_name": .string(Self.firstAutoName), "first_name_revision": .number(Double(firstRevision)),
                "workspace_name": .string(workspace.name), "workspace_name_source": .string(workspace.nameSource.rawValue),
                "workspace_name_revision": .number(Double(workspace.nameRevision)),
                "generated_title": .string(generatedTitle), "expected_name": .string(expected),
                "mode": .string(mode), "kept": .bool(keep), "user_name": .null,
                "later_generated_name": .null, "frames": frameStats,
            ]
            guard let settled else {
                let diagnostic = autoNameReadiness(workspace: workspace, tabID: created.key, windowID: windowID, expected: expected).diagnostic
                await cleanup()
                report["error"] = .string("auto-name scene did not settle: \(diagnostic)")
                return .object(report)
            }
            var finalSettled = settled
            var finalFrameStats = frameStats
            var finalGeneratedTitle = generatedTitle
            var finalExpectedName = expected
            if mode == "after_user_rename" {
                _ = try await connection.renameWorkspace(key, to: Self.userWorkspaceName, source: .user,
                                                          expectedNameRevision: workspace.nameRevision)
                let laterSummary: [String: Any] = ["sessionId": fixtureSession,
                                                    "title": Self.laterGeneratedName, "titleSource": "generated"]
                let laterTitle = AgentTurnStates.title(laterSummary)
                let laterGeneratedTitle = AgentTurnStates.title(laterSummary, includingPrompt: false)
                guard let laterGeneratedTitle, laterGeneratedTitle == Self.laterGeneratedName else {
                    return await failure("later generated title fixture did not produce the expected literal title")
                }
                AgentTurnStateStore.shared.apply(session: fixtureSession, state: nil, lastMessage: nil, muted: false,
                                                  title: laterTitle, generatedTitle: laterGeneratedTitle, detail: nil,
                                                  recordsTimeline: false, source: "capture-scene")
                let (laterSettled, laterFrameStats) = await autoNameSettled {
                    self.autoNameReady(workspace: workspace, tabID: created.key, windowID: windowID, expected: Self.userWorkspaceName,
                                       expectedSource: .user, expectedGeneratedTitle: laterGeneratedTitle)
                }
                guard let laterSettled else {
                    let diagnostic = autoNameReadiness(workspace: workspace, tabID: created.key, windowID: windowID,
                                                       expected: Self.userWorkspaceName, expectedSource: .user,
                                                       expectedGeneratedTitle: laterGeneratedTitle).diagnostic
                    await cleanup()
                    report["error"] = .string("user rename precedence did not settle: \(diagnostic)")
                    return .object(report)
                }
                finalSettled = laterSettled
                finalFrameStats = laterFrameStats
                finalGeneratedTitle = laterGeneratedTitle
                finalExpectedName = Self.userWorkspaceName
                report["user_name"] = .string(Self.userWorkspaceName)
                report["later_generated_name"] = .string(Self.laterGeneratedName)
            }
            report["workspace_name"] = .string(workspace.name)
            report["workspace_name_source"] = .string(workspace.nameSource.rawValue)
            report["workspace_name_revision"] = .number(Double(workspace.nameRevision))
            report["generated_title"] = .string(finalGeneratedTitle)
            report["expected_name"] = .string(finalExpectedName)
            report["frames"] = finalFrameStats
            var snapshotParams = params
            snapshotParams["window"] = .string(windowID)
            let snapshot = await DebugWindowSnapshot.captureAsync(snapshotParams, services: services)
            guard case .object(var result) = snapshot else {
                await cleanup()
                return snapshot
            }
            for (key, value) in report { result[key] = value }
            result["settled_ms"] = .number(finalSettled)
            guard result["error"] == nil else {
                await cleanup()
                return .object(result)
            }
            guard Self.pageComposited(result) else {
                await cleanup()
                result["error"] = .string("auto-name agent web view was not composited")
                return .object(result)
            }
            if !keep { await cleanup() }
            return .object(result)
        } catch {
            return await failure("auto-name scene failed: \(error)")
        }
    }
    /// A frame-based condition wait: no sleeps or socket polling.
    private func autoNameSettled(_ ready: @escaping () -> Bool) async -> (Double?, CmuxNextSettings.JSONValue) {
        frames.start()
        let settled = await frames.settled(until: ready, start: ContinuousClock.now, window: 100, deadline: 20_000)
        return (settled, frames.stop())
    }
    private func autoNameReady(workspace: WorkspaceModel, tabID: String, windowID: String, expected: String,
                               expectedSource: WorkspaceNameSource = .auto,
                               expectedGeneratedTitle: String = CaptureSceneRegistry.generatedAutoName) -> Bool {
        autoNameReadiness(workspace: workspace, tabID: tabID, windowID: windowID, expected: expected,
                          expectedSource: expectedSource, expectedGeneratedTitle: expectedGeneratedTitle).ready
    }

    private func autoNameReadiness(workspace: WorkspaceModel, tabID: String, windowID: String, expected: String,
                                   expectedSource: WorkspaceNameSource = .auto,
                                   expectedGeneratedTitle: String = CaptureSceneRegistry.generatedAutoName) -> (ready: Bool, diagnostic: String) {
        let tab = workspace.screens.flatMap(\.panes).flatMap(\.tabs).first(where: { $0.id == tabID })
        let tabFound = tab != nil
        let session = tab?.agentSession
        let sessionOK = session?.session == Self.autoNameSession
        let turns = AgentTurnStateStore.shared
        let hostKnown = session.map { $0.host == turns.localHost || turns.mirroredHosts.contains($0.host) } ?? false
        let actualGenerated = session.flatMap { turns.generatedTitle(for: $0) }
        let generatedOK = actualGenerated == expectedGeneratedTitle
        let actualGeneratedPreview = actualGenerated.map { String($0.prefix(32)) } ?? "-"
        let view = services.agentTabs.existingView(tabID)
        let page = view?.debugCaptureState
        let sidebarRow = services.windows.controller(for: windowID)?.sidebar.model.sections.flatMap(\.workspaces)
            .first(where: { $0.id.rawValue == workspace.id })
        let sidebarRowMatches = sidebarRow?.title == expected
        let pending = sidebarRow?.rowState.isPending == true
        let ready = workspace.name == expected && workspace.nameSource == expectedSource
            && tabFound && sessionOK && hostKnown && generatedOK && page?.ready == true && sidebarRowMatches && !pending
        let diagnostic = "name=\(workspace.name),source=\(workspace.nameSource.rawValue),expected=\(expected),tabFound=\(tabFound),sessionOK=\(sessionOK),hostKnown=\(hostKnown),generatedOK=\(generatedOK),actualGenerated=\(actualGeneratedPreview),sidebarRow=\(sidebarRowMatches),pending=\(pending),\(page?.diagnostic ?? "no view")"
        return (ready, String(diagnostic.prefix(420)))
    }
}
/// A deterministic capture of the native Session Info path. The fixture and click are the same
/// production paths a person uses; only the tunable and the readiness witness are capture-only
/// (``AgentPaneView/debugSessionInfoReadiness(pane:windowWidth:settle:)``).
extension CaptureSceneRegistry {
    static let sessionInfoNativeScene = "session-info-native"
    private func nativeSessionInfoReadiness(windowID: String) async -> (ready: Bool, report: CmuxNextSettings.JSONValue) {
        guard let controller = services.windows.controller(for: windowID),
              let key = controller.content?.focusedPane?.currentTabKey,
              let view = services.agentTabs.existingView(key) else {
            return (false, .object(["error": .string("native Session Info has no focused agent view")]))
        }
        return await view.debugSessionInfoReadiness(pane: key, windowWidth: { Double(controller.window?.frame.width ?? 0) }) { [frames] until in
            frames.start()
            let settled = await frames.settled(until: until, start: ContinuousClock.now, window: 100, deadline: 5_000)
            return (settled, frames.stop())
        }
    }
}
extension CaptureSceneRegistry {
    /// Removes the previous scene's fixture after the capture driver has finished its stills.
    func endSpacesSwitcher(force: Bool = false) async -> [String] {
        guard let fixture = services.spacesSwitcherFixture else { return [] }
        if services.spacesSwitcherLifecycleBusy && !force { return ["Spaces capture lifecycle is already running"] }
        let acquired = !services.spacesSwitcherLifecycleBusy
        if acquired { services.spacesSwitcherLifecycleBusy = true }
        defer { if acquired { services.spacesSwitcherLifecycleBusy = false } }
        let errors = await fixture.end()
        if errors.isEmpty, services.spacesSwitcherFixture === fixture { services.spacesSwitcherFixture = nil }
        return errors
    }
    /// Captures the original window after a second window owns a workspace in its own Space and the
    /// original sidebar has observed that window. All fixture IDs belong to this invocation.
    func renderSpacesSwitcher(_ params: [String: CmuxNextSettings.JSONValue], original: WindowController) async -> CmuxNextSettings.JSONValue {
        let daemon = services.machines.local
        guard let connection = daemon.connection, await connection.supportsProfiles else {
            return .object(["error": .string("spaces-switcher requires a daemon with profiles")])
        }
        guard !services.spacesSwitcherLifecycleBusy else {
            return .object(["error": .string("Spaces capture lifecycle is already running")])
        }
        services.spacesSwitcherLifecycleBusy = true
        defer { services.spacesSwitcherLifecycleBusy = false }
        let profile = ProfileID.generate()
        let windowID = UUID().uuidString.lowercased()
        let workspace = WorkspaceKey.generate()
        let windows = services.windows
        let sidebar = original.sidebar.container.sidebarView
        let design = DesignSettings.shared
        let showSpaces = design.sidebarSections.showSpaces
        let visibility = sidebar.spacesVisibility
        let width = original.sidebar.model.width
        let presentation = original.sidebar.model.presentation
        do {
            _ = try await connection.createProfile(name: "Capture Space", id: profile, color: GroupColor.blue.rawValue)
        } catch {
            return .object(["error": .string("creating capture Space: \(error)")])
        }
        services.spacesSwitcherFixture = SpacesSwitcherCaptureState(
            profileID: profile.rawValue, workspaceID: workspace.rawValue, windowID: windowID
        ) { [weak services, weak original] in
            guard let services else { return ["app services deallocated while cleaning capture fixture"] }
            var errors: [String] = []
            let daemon = services.machines.local
            let hasWorkspace = daemon.store.workspace(id: workspace.rawValue)
                != nil || services.windows.registry.members(of: windowID).contains(workspace.rawValue)
            if hasWorkspace {
                if let connection = daemon.connection {
                    do { _ = try await connection.closeWorkspace(workspace, endTerminals: true) }
                    catch { errors.append("workspace: \(error)") }
                } else {
                    errors.append("daemon disconnected while closing capture workspace")
                }
            }
            if let other = services.windows.controller(for: windowID) {
                services.windows.closeProgrammatically(other)
            }
            if errors.isEmpty {
                if let connection = daemon.connection {
                    do { _ = try await connection.deleteProfile(profile) }
                    catch { errors.append("Space: \(error)") }
                } else {
                    errors.append("daemon disconnected while deleting capture Space")
                }
            }
            DesignSettings.shared.sidebarSections.showSpaces = showSpaces
            if let original {
                original.sidebar.container.sidebarView.spacesVisibility = visibility
                original.sidebar.container.restore(width: width, presentation: presentation)
                original.sidebar.container.sidebarView.renderNow()
            }
            return errors
        }
        design.sidebarSections.showSpaces = true
        sidebar.spacesVisibility = .always
        original.sidebar.restore(width: 300, hidden: false)
        // `startWorkspace` claims the key before the daemon create runs. Keep the key registered
        // for cleanup even when the create throws after claiming it.
        var result: CmuxNextSettings.JSONValue
        do {
            let spawn = WorkspaceSpawn(name: "Capture", profile: profile, newTabPage: true, key: workspace)
            _ = try await windows.createWorkspace(spawn, on: daemon, into: windowID)
            windows.state(for: windowID).enterProfile(profile)
            windows.bringToFront(original)
            let key = SidebarProfileKey(profile.rawValue)
            let frames = BenchFrames()
            frames.start()
            let ready = await frames.settled(until: {
                guard let index = original.sidebar.model.profiles.firstIndex(where: { $0.id == key }) else {
                    return false
                }
                let hint = index < 8 ? index + 1 : (index == original.sidebar.model.profiles.count - 1 ? 9 : nil)
                return windows.controller(for: windowID)?.window != nil
                    && windows.registry.members(of: windowID).contains(workspace.rawValue)
                    && original.sidebar.model.activeProfileID != key
                    && sidebar.spaceDotIsDrawn(key)
                    && (hint.map { expected in
                        sidebar.shortcutHintSpaceFrames.contains { $0.digit == expected }
                    } ?? true)
                    && sidebar.spaceWindowMarks.elsewhere[key]?.windowID == windowID
            }, start: .now, window: 100, deadline: 8_000)
            _ = frames.stop()
            if ready != nil {
                sidebar.renderNow()
                sidebar.layoutSubtreeIfNeeded()
                var snapshot = params
                snapshot["window"] = .string(original.state.id)
                result = await DebugWindowSnapshot.captureAsync(snapshot, services: services)
                if case .object(var report) = result {
                    report["scene"] = .string("spaces-switcher")
                    report["marked_space"] = .string(profile.rawValue)
                    report["other_window"] = .string(windowID)
                    result = .object(report)
                }
            } else {
                result = .object(["error": .string("the original switcher did not show the second window’s Space")])
            }
        } catch {
            result = .object(["error": .string("creating capture workspace: \(error)")])
        }
        if case .object(var report) = result {
            let shouldEnd = report["error"] != nil || params["path"]?.stringValue != nil
            if shouldEnd {
                let cleanupErrors = await endSpacesSwitcher(force: true)
                if !cleanupErrors.isEmpty {
                    if report["error"] == nil { report["error"] = .string("spaces-switcher fixture cleanup failed") }
                    report["cleanup_errors"] = .array(cleanupErrors.map(CmuxNextSettings.JSONValue.string))
                }
                result = .object(report)
            }
        } else if params["path"]?.stringValue != nil {
            _ = await endSpacesSwitcher(force: true)
        }
        return result
    }
}
#endif
