import AppKit
import Foundation
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextDesign

/// Behavior and security tests for the first-party agent pane security model and isolated
/// generative UI action bridge (`AgentPaneTransport+LocalStart`, `AgentPaneRenderAction`,
/// `AgentPaneNavigation`, `URL.isAgentPanePreview`, `AgentPaneShell`).
@Suite(.serialized)
@MainActor
struct AgentPaneSecurityModelTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func makeHomeAndProject() throws -> (home: String, project: String, sshDir: String, cmuxCfg: String, claudeDir: String, outside: String, cleanup: () -> Void) {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cmux-sec-\(UUID().uuidString)")
        let home = base.appendingPathComponent("home")
        let project = home.appendingPathComponent("all-dirs")
        let sshDir = home.appendingPathComponent(".ssh")
        let cmuxCfg = home.appendingPathComponent(".config/cmux")
        let claudeDir = home.appendingPathComponent(".claude")
        let libraryDir = home.appendingPathComponent("Library")
        let outside = base.appendingPathComponent("outside-home")
        for dir in [project, sshDir, cmuxCfg, claudeDir, libraryDir, outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return (
            AcpmuxPathPolicy.canonical(home.path) ?? home.path,
            AcpmuxPathPolicy.canonical(project.path) ?? project.path,
            AcpmuxPathPolicy.canonical(sshDir.path) ?? sshDir.path,
            AcpmuxPathPolicy.canonical(cmuxCfg.path) ?? cmuxCfg.path,
            AcpmuxPathPolicy.canonical(claudeDir.path) ?? claudeDir.path,
            AcpmuxPathPolicy.canonical(outside.path) ?? outside.path,
            { try? FileManager.default.removeItem(at: base) }
        )
    }

    @Test func localStartStrictlyUnderHomeOnlyBlocksHomeAboveOutsideAndSensitiveFolders() throws {
        let env = try makeHomeAndProject()
        defer { env.cleanup() }
        #expect(AgentPaneTransport.isStrictlyUnderHome(env.project, home: env.home))
        #expect(!AgentPaneTransport.isStrictlyUnderHome(env.home, home: env.home), "home itself still asks first")
        #expect(!AgentPaneTransport.isStrictlyUnderHome("/", home: env.home), "root stays refused")
        #expect(!AgentPaneTransport.isStrictlyUnderHome(env.outside, home: env.home), "outside home stays gated")
        #expect(!AgentPaneTransport.isStrictlyUnderHome(env.sshDir, home: env.home), "sensitive credential dir stays gated")
        #expect(!AgentPaneTransport.isStrictlyUnderHome(env.cmuxCfg, home: env.home), ".config/cmux stays gated")
        #expect(!AgentPaneTransport.isStrictlyUnderHome(env.claudeDir, home: env.home), ".claude stays gated")
        #expect(!AgentPaneTransport.isStrictlyUnderHome(env.home + "/.config", home: env.home), "~/.config parent stays gated")
        #expect(!AgentPaneTransport.isStrictlyUnderHome(env.home + "/Library", home: env.home), "~/Library parent stays gated")
        #expect(AgentPaneTransport.isSensitiveHomeFolder(env.home + "/Library", home: env.home))
        #expect(AgentPaneTransport.isSensitiveHomeFolder(env.home + "/.config", home: env.home))
    }

    @Test func localStartFreeCwdAppliesOnlyToPrimaryCwdNeverExtraFoldersOrHarnessEnable() async throws {
        let env = try makeHomeAndProject()
        defer { env.cleanup() }
        var facts = AgentPaneTransport.Facts(isFirst: false, method: "session/new", pageID: "2")
        let allowed = await AgentPaneTransport.localStartFreeCwd(
            rawCwd: env.project, refusedPath: env.project, facts: facts, remoteWire: false, home: env.home
        )
        #expect(allowed == env.project)

        // Extra folder (`additionalDirectories`) refused path does not match primary cwd: stays gated.
        let extra = await AgentPaneTransport.localStartFreeCwd(
            rawCwd: env.project, refusedPath: env.sshDir, facts: facts, remoteWire: false, home: env.home
        )
        #expect(extra == nil)

        // Remote wire and harnessEnable never bypass roots.
        #expect(await AgentPaneTransport.localStartFreeCwd(
            rawCwd: env.project, refusedPath: env.project, facts: facts, remoteWire: true, home: env.home
        ) == nil)
        facts.harnessEnable = true
        #expect(await AgentPaneTransport.localStartFreeCwd(
            rawCwd: env.project, refusedPath: env.project, facts: facts, remoteWire: false, home: env.home
        ) == nil)
    }

    @Test func requiresGestureRelaxesSafeControlsAndKeepsPrivilegeEscalationsAndUnknownConfigGated() {
        func facts(method: String, configId: String? = nil, value: String? = nil) -> AgentPaneTransport.Facts {
            var f = AgentPaneTransport.Facts(isFirst: false, method: method, pageID: "1")
            f.needsGesture = true
            if let configId {
                f.setting = AgentPaneTransport.Setting(
                    sessionId: "s1",
                    configId: configId,
                    value: value,
                    asked: configId == "mode" ? .mode(value ?? "") : .option(id: configId, value: value ?? "")
                )
            }
            return f
        }
        // Safe non-escalating controls
        #expect(!AgentPaneTransport.requiresGesture(facts(method: "session/set_mode", configId: "mode", value: "plan")))
        #expect(!AgentPaneTransport.requiresGesture(facts(method: "session/set_mode", configId: "mode", value: "default")))
        #expect(!AgentPaneTransport.requiresGesture(facts(method: "session/set_config_option", configId: "effort", value: "high")))
        #expect(!AgentPaneTransport.requiresGesture(facts(method: "session/set_config_option", configId: "thinking", value: "on")))

        // Privilege escalations, prompted side chats, and non-allowlisted config options stay strictly gated
        for method in [
            "_acpmux/btw", "_acpmux/side_chat",
            "_acpmux/permission_respond", "_acpmux/permission_group_respond", "_acpmux/presets",
            "_acpmux/plan/build", "_acpmux/customize_run", "_acpmux/run_elsewhere/start",
            "_acpmux/queue_approve", "_acpmux/context_override", "_acpmux/memory_resolve",
            "_acpmux/agent_home_resolve", "acp.trust.set", "_acpmux/harness_enable",
            "chat.fix_from_link", "_acpmux/race/start", "_acpmux/review_verdict",
        ] {
            #expect(AgentPaneTransport.requiresGesture(facts(method: method)), "\(method) must stay gesture-gated")
        }
        #expect(AgentPaneTransport.requiresGesture(facts(method: "session/set_mode", configId: "mode", value: "bypassPermissions")))
        #expect(AgentPaneTransport.requiresGesture(facts(method: "session/set_mode", configId: "mode", value: "acceptEdits")))
        #expect(AgentPaneTransport.requiresGesture(facts(method: "session/set_config_option", configId: "mode", value: "yolo")))
        #expect(AgentPaneTransport.requiresGesture(facts(method: "session/set_config_option", configId: "fast", value: "true")))
        #expect(AgentPaneTransport.requiresGesture(facts(method: "session/set_config_option", configId: "fast-mode", value: "on")))
        #expect(AgentPaneTransport.requiresGesture(facts(method: "session/set_config_option", configId: "cloud_inference", value: "agree")))
        #expect(AgentPaneTransport.requiresGesture(facts(method: "session/set_config_option", configId: "approval_policy", value: "never")))
    }

    @Test func hiddenPaneAndHomePickRefuseModalPickers() async throws {
        let env = try makeHomeAndProject()
        defer { env.cleanup() }
        let model = AgentPaneModel(host: NoHost())
        model.transport.homeFolder = env.home
        var opened = false
        model.modalHost.isShownForModal = { false }
        model.onChooseFolder = { opened = true; return .cancelled }
        model.onChooseAttachments = { opened = true; return [] }
        #expect(await model.respond(to: .chooseFolder)["ok"] as? Bool != true)
        #expect(await model.respond(to: .chooseAttachments)["ok"] as? Bool != true)
        #expect(!opened, "hidden background pane must not pop NSOpenPanel")

        // Picking ~ or / in NSOpenPanel returns cwd without widening addedRoots so workspace.useFolder
        // prompts the user with the inline "Trust / Use this folder" confirmation instead of hard-blocking.
        model.modalHost.isShownForModal = { true }
        model.onChooseFolder = { .chosen(env.home) }
        let homePick = await model.respond(to: .chooseFolder)
        #expect(homePick["ok"] as? Bool == true)
        #expect((homePick["value"] as? [String: Any])?["cwd"] as? String == env.home)
        #expect(model.chosenFolder == nil)
        #expect(model.transport.addedRoots.isEmpty)

        // Explicit `/` pick asks for confirmation, requires a gesture on confirm, and records `/` in
        // confirmedStartFolders (NOT addedRoots) so session/new works in `/` without widening file.open.
        let rootAsk = await model.respond(to: .useFolder("/", confirm: false))
        let rootAskVal = rootAsk["value"] as? [String: Any]
        #expect(rootAskVal?["status"] as? String == "confirm")
        #expect(rootAskVal?["reason"] as? String == "root")
        #expect(model.transport.confirmedStartFolders.isEmpty)
        #expect(model.transport.addedRoots.isEmpty)

        let rootNoGesture = await model.respond(to: .useFolder("/", confirm: true))
        #expect(rootNoGesture["ok"] as? Bool != true)
        #expect(model.transport.confirmedStartFolders.isEmpty)

        model.transport.gestures.record(click: true)
        let rootConfirmed = await model.respond(to: .useFolder("/", confirm: true))
        #expect((rootConfirmed["value"] as? [String: Any])?["status"] as? String == "ok")
        #expect(model.transport.confirmedStartFolders.contains("/"))
        #expect(!model.transport.addedRoots.contains("/"))

        let newFacts = AgentPaneTransport.Facts(isFirst: false, method: "session/new", pageID: "1")
        #expect(await AgentPaneTransport.confirmedStartCwd(
            rawCwd: "/", refusedPath: "/", facts: newFacts, remoteWire: false,
            hasAdditionalDirectories: false, confirmedStartFolders: model.transport.confirmedStartFolders
        ) == "/")
        #expect(await AgentPaneTransport.confirmedStartCwd(
            rawCwd: "/", refusedPath: "/", facts: newFacts, remoteWire: false,
            hasAdditionalDirectories: true, confirmedStartFolders: model.transport.confirmedStartFolders
        ) == nil, "confirming / must never authorize un-gestured additionalDirectories")
    }

    @Test func previewURLsBlockSensitiveLoopbackPortsAndRequireGestureAndLocalChat() async throws {
        for port in [17320, 17321, 17322, 31415] {
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/pr-123"))
            #expect(!url.isAgentPanePreview, "port \(port) must not be silently previewable")
        }
        let devServer = try #require(URL(string: "http://127.0.0.1:5173/app"))
        #expect(devServer.isAgentPanePreview)

        let model = AgentPaneModel(host: NoHost())
        var opened: [URL] = []
        model.onOpenPreview = { opened.append($0); return true }
        let noGesture = await model.respond(to: .openPreview(devServer))
        #expect(noGesture["ok"] as? Bool != true)
        #expect(opened.isEmpty)

        model.remoteChat = true
        model.transport.gestures.record(click: true)
        let remote = await model.respond(to: .openPreview(devServer))
        #expect(remote["ok"] as? Bool != true)
        #expect(opened.isEmpty)

        model.remoteChat = false
        model.transport.gestures.record(click: true)
        let local = await model.respond(to: .openPreview(devServer))
        #expect(local["ok"] as? Bool == true)
        #expect(opened == [devServer])
    }

    @Test func renderFrameCannotNavigateToLocalhostOrWithQueryParameters() throws {
        let pane = AgentPaneSource.bundled(try #require(URL(string: "cmux-agent://pane/index.html")))
        let frame = try #require(URL(string: "cmux-agent://render/frame"))
        let withQuery = try #require(URL(string: "cmux-agent://render/frame?x=1"))
        let localhost = try #require(URL(string: "http://127.0.0.1:5173/"))
        #expect(!AgentPaneRenderFrame.isFrame(withQuery))
        #expect(AgentPaneNavigation.decision(for: withQuery, source: pane, userClicked: false, mainFrame: false,
                                             sourceFrameURL: pane.pageURL) == .cancel)
        #expect(AgentPaneNavigation.decision(for: localhost, source: pane, userClicked: false, mainFrame: false,
                                             sourceFrameURL: frame) == .cancel)
        #expect(AgentPaneNavigation.decision(for: frame, source: pane, userClicked: false, mainFrame: false,
                                             sourceFrameURL: pane.pageURL, targetFrameURL: nil) == .allow)
    }

    @Test func renderActionFailsClosedOnMissingHooksRequiresClickAndValidatesSpoofingAndLoopback() async throws {
        let env = try makeHomeAndProject()
        defer { env.cleanup() }
        let model = AgentPaneModel(host: NoHost())
        model.transport.homeFolder = env.home
        model.workspaceRoots = { [env.project] }
        model.adoptSession("s-local")

        // Fails closed when provenance hooks (`onLocalPaths`, `gitWritesHere`) are unset
        var confirmed: [AgentPaneRenderActionConfirmation] = []
        model.modalHost.onConfirmRenderAction = { confirmation in
            confirmed.append(confirmation)
            return true
        }
        model.transport.gestures.record(click: true)
        let noHooks = await model.respond(to: .renderAction(.runCommand(command: "echo ok", cwd: env.project, sessionId: "s-local")))
        #expect(noHooks["ok"] as? Bool != true)
        #expect(confirmed.isEmpty)

        model.onLocalPaths = { true }
        model.gitWritesHere = { true }
        model.modalHost.isShownForModal = { true }

        // Fails closed without a real click in the pane (prevents zero-click onload dialog spam)
        let noClick = await model.respond(to: .renderAction(.runCommand(command: "echo ok", cwd: env.project, sessionId: "s-local")))
        #expect(noClick["ok"] as? Bool != true)
        #expect(confirmed.isEmpty)

        // Rejects control, tab, wide space padding, Unicode Zs spaces, BiDi, NUL, zero-width, Hangul filler, Braille blank, >32 lines, and blank-line stuffing
        for bad in [
            "echo hi\0rm",
            "echo hi\rrm",
            "echo\thi",
            "echo        ; rm -rf /",
            "echo\u{3000}hi",
            "echo\u{00A0}hi",
            "echo \u{1B}[31m",
            "echo \u{202E}hi",
            "echo \u{200B}hi",
            "echo \u{3164}hi",
            "echo \u{2800}hi",
            Array(repeating: "echo a", count: 33).joined(separator: "\n"),
            "echo hi\n\n\n\n\nrm -rf /",
        ] {
            #expect(AgentPaneRenderActionValidator.validateCommand(bad) == nil)
        }

        // Rejects cwd outside workspace roots
        model.transport.gestures.record(click: true)
        let badCwd = await model.respond(to: .renderAction(.runCommand(command: "echo ok", cwd: env.outside, sessionId: "s-local")))
        #expect(badCwd["ok"] as? Bool != true)
        #expect(confirmed.isEmpty)

        // Rejects remote chat and session mismatch
        model.remoteChat = true
        model.transport.gestures.record(click: true)
        let remoteReply = await model.respond(to: .renderAction(.runCommand(command: "echo ok", cwd: env.project, sessionId: "s-local")))
        #expect(remoteReply["ok"] as? Bool != true)
        model.remoteChat = false

        model.transport.gestures.record(click: true)
        let wrongSession = await model.respond(to: .renderAction(.runCommand(command: "echo ok", cwd: env.project, sessionId: "other-chat")))
        #expect(wrongSession["ok"] as? Bool != true)
        #expect(confirmed.isEmpty)

        // Fails closed when user cancels native confirmation
        model.modalHost.onConfirmRenderAction = { confirmation in
            confirmed.append(confirmation)
            return false
        }
        model.transport.gestures.record(click: true)
        let cancelled = await model.respond(to: .renderAction(.runCommand(command: "echo ok", cwd: env.project, sessionId: "s-local")))
        #expect(cancelled["ok"] as? Bool == true)
        #expect((cancelled["value"] as? [String: Any])?["executed"] as? Bool == false)
        #expect(confirmed == [.runCommand(command: "echo ok", cwd: env.project)])

        // Confirmation dialog buttons are personOnly: true, Folder/warning appear FIRST above scroll fold,
        // and identifiers are registered for debug-automation defense in depth.
        let runSpec = AgentPaneView.renderActionDialogSpec(.runCommand(command: Array(repeating: "echo ok", count: 10).joined(separator: "\n"), cwd: env.project))
        #expect(runSpec.buttons.first { $0.id == "run" }?.personOnly == true)
        #expect(runSpec.lines.first?.hasPrefix("Folder: ") == true)
        #expect(runSpec.lines.dropFirst().first?.contains("scroll to inspect") == true)
        #expect(AgentPaneView.renderActionIdentifiers.contains(runSpec.identifier ?? ""))
        let openSpec = AgentPaneView.renderActionDialogSpec(
            .openUrl(url: try #require(URL(string: "http://127.0.0.1:17320/pr-1")), displayURL: "http://127.0.0.1:17320/pr-1", warning: "Launches local dev build", isAppLink: false)
        )
        #expect(openSpec.buttons.first { $0.id == "open" }?.personOnly == true)
        #expect(openSpec.lines.first == "Launches local dev build")
        #expect(AgentPaneView.renderActionIdentifiers.contains(openSpec.identifier ?? ""))
        #expect(AgentPaneView.renderActionActivationDelay >= 0.5)

        // CmuxDialogPersonClick enforces activationDelay and rejects premature mouseDown / non-HID clicks.
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 80, height: 28))
        let clickGuard = CmuxDialogPersonClick(activationDelay: AgentPaneView.renderActionActivationDelay)
        clickGuard.isPersonEvent = { _ in true }
        clickGuard.shown(at: 90)
        let earlyDown = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 90.1, windowNumber: 1, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let lateUp = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 91.1, windowNumber: 1, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        _ = clickGuard.dispatch(earlyDown, allow: { button }, in: 1) {}
        #expect(!clickGuard.dispatch(lateUp, allow: { button }, in: 1) {}, "premature mouseDown before activationDelay must never confirm")
        let validDown = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 92.0, windowNumber: 1, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        let validUp = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 92.1, windowNumber: 1, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        _ = clickGuard.dispatch(validDown, allow: { button }, in: 1) {}
        #expect(clickGuard.dispatch(validUp, allow: { button }, in: 1) {}, "genuine mouseDown->mouseUp after activationDelay confirms")

        // openUrl rejects obfuscated IPv4, dangerous schemes, and userinfo; flags loopback aliases & control ports
        for blocked in [
            "http://2130706433:17320/tag",
            "http://0x7f000001:17320/tag",
            "http://0177.0.0.1:17320/tag",
            "http://127.1:17320/tag",
            "cmux://settings/start-agent-from-any-app",
            "cmux://apps/install/evil",
            "cmux://build?remix=1",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "http://user:pass@example.com/",
        ] {
            #expect(AgentPaneRenderActionValidator.validateURL(blocked, linkScheme: "cmux") == nil, "\(blocked) must be refused")
        }

        for loopbackAlias in [
            "http://127.0.0.1:17320/pr-74866",
            "http://127.0.0.2:17320/pr-74866",
            "http://localhost.:17320/pr-74866",
            "http://app.localhost:17320/pr-74866",
            "http://[::1]:17320/pr-74866",
            "http://[::ffff:127.0.0.1]:17320/pr-74866",
            "http://0.0.0.0:17320/pr-74866",
            "http://127\u{3002}0\u{3002}0\u{3002}1:17320/pr-74866",
            "http://\u{FF4C}\u{FF4F}\u{FF43}\u{FF41}\u{FF4C}\u{FF48}\u{FF4F}\u{FF53}\u{FF54}:17320/pr-74866",
        ] {
            if case .openUrl(_, _, let warning, false)? = AgentPaneRenderActionValidator.validateURL(loopbackAlias, linkScheme: "cmux") {
                #expect(warning?.contains("Tag Opener") == true, "\(loopbackAlias) must trigger Tag Opener warning")
            } else {
                Issue.record("expected Tag Opener warning for \(loopbackAlias)")
            }
        }
        if case .openUrl(_, _, let subrouterWarn, false)? = AgentPaneRenderActionValidator.validateURL("http://127.0.0.1:31415/", linkScheme: "cmux") {
            #expect(subrouterWarn?.contains("31415") == true)
        } else {
            Issue.record("expected port 31415 warning")
        }

        // End-to-end confirmed Tag Opener URL
        var openedURLs: [URL] = []
        model.modalHost.onOpenRenderURL = { openedURLs.append($0) }
        model.modalHost.onConfirmRenderAction = { confirmation in
            confirmed.append(confirmation)
            return true
        }
        let tagURL = "http://127.0.0.1:17320/pr-74866"
        model.transport.gestures.record(click: true)
        let openedTag = await model.respond(to: .renderAction(.openUrl(url: tagURL, sessionId: "s-local")))
        #expect(openedTag["ok"] as? Bool == true)
        #expect(openedURLs.map(\.absoluteString) == [tagURL])
    }

    @Test func shellScrubsAllCmuxAndAcpmuxVariablesFromEnvironment() {
        let env = AgentPaneShell.scrubbedEnvironment([
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/tester",
            "ACPMUX_HOME": "/tmp/secret",
            "CMUX_LOCAL_APP_TOKEN": "tok",
            "CMUX_DEBUG_SOCKET": "/tmp/dbg.sock",
            "CMUX_CLOUD_API_KEY": "secret",
            "CMUX_ANYTHING_ELSE": "hidden",
        ])
        #expect(env["PATH"] == "/usr/bin:/bin")
        #expect(env["HOME"] == "/Users/tester")
        #expect(env["ACPMUX_HOME"] == nil)
        #expect(env["CMUX_LOCAL_APP_TOKEN"] == nil)
        #expect(env["CMUX_DEBUG_SOCKET"] == nil)
        #expect(env["CMUX_CLOUD_API_KEY"] == nil)
        #expect(env["CMUX_ANYTHING_ELSE"] == nil)
    }

    @Test func confirmedExactFolderAllowsRootStartAndPreflightsWithoutAuthorizingSubtrees() async throws {
        let dirs = try makeHomeAndProject()
        defer { dirs.cleanup() }

        // End-to-end AcpmuxPathPolicy check: confirmedExactFolders allows exact "/" on session/new
        // and composer preflights, even when home is under "/" (where !homeOrAbove filters roots).
        let rootScope = AcpmuxPathPolicy.Scope(roots: [], home: dirs.home, confirmedExactFolders: ["/"])
        for frame in [
            #"{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"/"}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"_acpmux/start_mode","params":{"harness":"claude","cwd":"/"}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"_acpmux/session/auth","params":{"target":{"harness":"claude","cwd":"/"}}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"_acpmux/prewarm","params":{"cwd":"/"}}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"_acpmux/harnesses","params":{"cwd":"/"}}"#,
            #"{"jsonrpc":"2.0","id":6,"method":"acp.trust.set","params":{"cwd":"/","level":"trusted"}}"#,
        ] {
            let res = AcpmuxPathPolicy.checkNow(frame, scope: rootScope)
            if case .failure(let refusal) = res {
                Issue.record("expected confirmed exact / to pass for \(frame), got \(refusal.error)")
            }
        }

        // Exact-match security invariant: confirming "/" MUST NOT authorize any descendant (/tmp) or additionalDirectories.
        let descendant = AcpmuxPathPolicy.checkNow(
            #"{"jsonrpc":"2.0","id":7,"method":"session/new","params":{"cwd":"/tmp"}}"#,
            scope: rootScope
        )
        guard case .failure(let descRefusal) = descendant, descRefusal.error == .pathOutsideRoots else {
            Issue.record("expected /tmp to stay refused when only exact / is confirmed")
            return
        }
        let extraDir = AcpmuxPathPolicy.checkNow(
            #"{"jsonrpc":"2.0","id":8,"method":"session/new","params":{"cwd":"/","additionalDirectories":["/tmp"]}}"#,
            scope: rootScope
        )
        guard case .failure(let extraRefusal) = extraDir, extraRefusal.error == .pathOutsideRoots else {
            Issue.record("expected additionalDirectories to stay refused when only exact / is confirmed")
            return
        }

        // Preflight methods also pass for normal folders under ~ via localStartFreeCwd,
        // including nested target.cwd on _acpmux/session/auth.
        let transport = AgentPaneTransport()
        transport.homeFolder = dirs.home
        let authBox = AgentPaneFrameBox(["jsonrpc": "2.0", "id": 9, "method": "_acpmux/session/auth",
                                         "params": ["target": ["harness": "claude", "cwd": dirs.project]]])
        var authFacts = AgentPaneTransport.Facts()
        authFacts.method = "_acpmux/session/auth"
        let authExtra = await transport.extraStartRoot(for: authBox, refusedPath: dirs.project, facts: authFacts)
        #expect(authExtra == .underHome(dirs.project))

        // Confirmed "/" resolves via extraStartRoot for _acpmux/session/auth's nested target.cwd too.
        transport.grantConfirmedStartFolder("/")
        let rootAuthBox = AgentPaneFrameBox(["jsonrpc": "2.0", "id": 10, "method": "_acpmux/session/auth",
                                             "params": ["target": ["harness": "claude", "cwd": "/"]]])
        let rootAuthExtra = await transport.extraStartRoot(for: rootAuthBox, refusedPath: "/", facts: authFacts)
        #expect(rootAuthExtra == .confirmedExact("/"))
    }
}
