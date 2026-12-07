import CmuxNextCloud
import CmuxNextDictation
import CmuxNextSettings
import Foundation

extension AgentPaneRequest {
    private nonisolated static let maximumUploadStageChunk = 512 * 1024

    nonisolated static func uploadStage(_ method: String, _ params: [String: Any]?) -> AgentPaneRequest {
        guard let params else { return .unsupported(method) }
        switch method {
        case "chat.upload.begin":
            guard let name = params["name"] as? String, AgentPaneUpload.isFileName(name),
                  let size = (params["size"] as? NSNumber)?.intValue, size >= 0 else { return .unsupported(method) }
            let batchToken = params["batchToken"] as? String
            var batch: [AgentPaneUploadBatchEntry]?
            if let list = params["batch"] as? [[String: Any]] {
                guard !list.isEmpty else { return .unsupported(method) }
                let parsed = list.compactMap { item -> (String, Int)? in
                    guard let n = item["name"] as? String, AgentPaneUpload.isFileName(n), let s = (item["size"] as? NSNumber)?.intValue,
                          s >= 0 else { return nil }
                    return (n, s)
                }
                guard parsed.count == list.count else { return .unsupported(method) }
                batch = parsed.map { AgentPaneUploadBatchEntry(name: $0.0, size: $0.1) }
            }
            let begin = AgentPaneUploadStageRequest.begin(name: name, size: size, batchToken: batchToken, batch: batch)
            // A begin that names a Send (any of its three fields) goes only under that Send's ticket.
            guard ["sessionId", "promptId", "ticket"].contains(where: { params[$0] != nil }) else { return .uploadStage(begin) }
            guard let ticket = AgentPaneUploadSendTicket(beginParams: params) else { return .unsupported(method) }
            return .uploadStageForSend(begin, ticket)
        case "chat.upload.chunk":
            guard let token = params["token"] as? String, (1...128).contains(token.utf8.count),
                  let offset = (params["offset"] as? NSNumber)?.intValue, offset >= 0,
                  let text = params["data"] as? String,
                  // Its bytes are decoded where they are written, off the main thread (AgentPaneUploadWriter).
                  let data = AgentPaneUploadChunk(base64: text), data.count <= maximumUploadStageChunk else { return .unsupported(method) }
            return .uploadStage(.chunk(token: token, offset: offset, data: data))
        case "chat.upload.finish":
            guard let token = params["token"] as? String, (1...128).contains(token.utf8.count) else { return .unsupported(method) }
            return .uploadStage(.finish(token: token))
        case "chat.upload.cancel":
            guard let token = params["token"] as? String, (1...128).contains(token.utf8.count) else { return .unsupported(method) }
            return .uploadStage(.cancel(token: token))
        default: return .unsupported(method)
        }
    }

    /// `pane.action {id: "preview"}`: its `url` comes from transcript text, so only a local page
    /// (``Foundation/URL/isAgentPanePreview``) reaches the App.
    private static func preview(_ params: [String: Any]?, method: String) -> AgentPaneRequest {
        let toggle = params?["mode"] as? String == "toggle"
        guard let raw = params?["url"] else { return .preview(url: nil, toggle: toggle) }
        guard let text = raw as? String, text.count <= maximumOpenTabText, URL(string: text)?.isAgentPanePreview == true else {
            return .unsupported(method)
        }
        return .preview(url: text, toggle: toggle)
    }

    /// The chat folder a header action names: an absolute path, or one written from the home
    /// folder (`~/code/cmux`, as acpmux may record it), expanded (cx-awk8). Else none.
    private static func headerFolder(_ text: String) -> String? {
        guard !text.contains("\0") else { return nil }
        let path = text == "~" || text.hasPrefix("~/") ? NSHomeDirectory() + text.dropFirst() : text
        return path.hasPrefix("/") ? String(path.prefix(maximumOpenTabText)) : nil
    }

    /// Decodes a `WKScriptMessage.body` (a dictionary once bridged).
    public init(body: Any) {
        guard let object = body as? [String: Any], let method = object["method"] as? String else {
            self = .unsupported("")
            return
        }
        let params = object["params"] as? [String: Any]
        if method.hasPrefix("imessage.") {
            self = AgentPaneIMessageAction(rawValue: String(method.dropFirst("imessage.".count))).map(Self.imessage) ?? .unsupported(method)
            return
        }
        if AgentPaneCloudReservationRequest.methods.contains(method) {
            self = AgentPaneCloudReservationRequest(method: method, params: params).map(Self.cloudReservation) ?? .unsupported(method)
            return
        }
        if AgentPaneCloudEnvironmentRequest.methods.contains(method) {
            self = AgentPaneCloudEnvironmentRequest(method: method, params: params).map(Self.cloudEnvironment) ?? .unsupported(method)
            return
        }
        if AgentPaneCloudSnapshotRequest.methods.contains(method) { self = AgentPaneCloudSnapshotRequest(method: method, params: params).map(Self.cloudSnapshotList) ?? .unsupported(method); return }
        if AgentPaneCloudSpareWarmRequest.methods.contains(method) { self = AgentPaneCloudSpareWarmRequest(method: method, params: params).map(Self.cloudSpareWarm) ?? .unsupported(method); return }
        if AgentPaneCloudFolderEnvRequest.methods.contains(method) {
            self = AgentPaneCloudFolderEnvRequest(method: method, params: params).map(Self.cloudFolderEnv) ?? .unsupported(method)
            return
        }
        if AgentPaneCloudRepositoryRequest.methods.contains(method) {
            self = AgentPaneCloudRepositoryRequest(method: method, params: params).map(Self.cloudRepository) ?? .unsupported(method)
            return
        }
        if AgentPaneGitHubRequest.methods.contains(method) {
            self = AgentPaneGitHubRequest(method: method, params: params).map(Self.gitHub) ?? .unsupported(method)
            return
        }
        switch method {
        // Rust's (cmux-agent-pane-policy page_request.rs): it checks the params and names the case.
        case "ready", "chat.missing", "chat.persistSession", "chat.cloudStartQueue", "chat.unsentDraft", "chat.leftover",
             "chat.leftoverTaken", "pane.checkpointAvailability", "pane.composerFilled", "pane.commandAvailability",
             "pane.framePacing", "pane.setRemoteControl", "pane.noticeAction", "pane.clientReady", "pane.painted",
             "pane.renderFailed", "pane.inputEchoed", "pane.launchSettle", "pane.renderRate", "tab.typeAhead", "harness.update",
             "acpmux.restart", "harness.restart", "shell.run", "shell.complete", "newTab.inputReady", "newTab.touched", "newTab.viewShown",
             "newTab.context", "newTab.cloudPick", "newTab.warm", "newTab.setTemplate", "tab.jump", "project.browse",
             "sandbox.state", "cloud.handoffTurn", "cloud.signInCancel", "cloud.signIn", "sandbox.run", "workspace.chooseFolder",
             "chat.folder.choose", "machine.share.self", "chat.attach.choose", "chat.attach.external", "workspace.useFolder",
             "project.list", "agent.avatar", "agent.avatar.set", "agent.avatar.remove", "agent.mini", "agent.mini.show",
             "chief.face", "project.icon", "chats.open", "chats.openInTerminal", "chats.watch", "chats.resume", "app.action",
             "pane.moveToMachine", "pane.tabState", "pane.tabRowTools", "pane.toast", "pane.copyText", "customizations.menu",
             "pane.tabRowTools.openMenu", "chat.btw.inline", "chat.sideChat", "chat.offer.open", "cloud.preview.open",
             "editors.list", "quick.dismiss", "quick.openInWindow", "quick.setOnTop", "quick.setCollapsed", "quick.floatingState",
             "quick.context", "composer.capture", "git.githubRepository", "transport.open", "transport.gesture.release",
             "transport.close", "dictation.toggle", "dictation.start", "dictation.stop", "dictation.cancel", "dictation.handoff",
             "dictation.sources", "dictation.audio", "dictation.recording.upload", "dictation.recording.cancel",
             "dictation.openSettings", "action.run":
            self = Self.policyDecoded(method: method, params: params) ?? .unsupported(method)
        case "uiPointer.report":
            guard let params, JSONSerialization.isValidJSONObject(params),
                  let data = try? JSONSerialization.data(withJSONObject: params),
                  let text = String(data: data, encoding: .utf8) else { self = .unsupported(method); return }
            self = .uiPointerReport(text)
        case "newTab.toolbarMenu":
            let number: (String) -> Double? = { key in
                guard let value = params?[key], !(value is Bool), let double = (value as? NSNumber)?.doubleValue, double.isFinite else { return nil }
                return double
            }
            if let button = (params?["button"] as? String).flatMap(AgentPaneNewTabToolbarButton.init(rawValue:)),
               let x = number("x"), let y = number("y"), let width = number("width"), let height = number("height"),
               width > 0, height > 0 {
                self = .newTabToolbarMenu(button: button, x: x, y: y, width: width, height: height)
            } else {
                self = .unsupported(method)
            }
        case "pane.saveLog":
            if let save = AgentPaneSave(text: params?["text"], suggestedName: params?["suggestedName"], kind: .log) {
                self = .saveFile(save)
            } else {
                self = .unsupported(method)
            }
        case "pane.finishSound":
            if let kind = (params?["kind"] as? String).flatMap(AgentPaneFinishSound.Kind.init(rawValue:)) {
                self = .finishSound(kind)
            } else {
                self = .unsupported(method)
            }
        case "pane.saveFile":
            // A document's kind only: the inspector's log has its own method.
            if let kind = (params?["kind"] as? String).flatMap(AgentPaneSave.Kind.init(rawValue:)), kind != .log,
               let save = AgentPaneSave(text: params?["text"], suggestedName: params?["suggestedName"], kind: kind) {
                self = .saveFile(save)
            } else {
                self = .unsupported(method)
            }
        case "pane.showContextUsage", "pane.showDictation", "pane.setScrollToBottomOnSend":
            if let show = params?["show"] as? Bool {
                let path: [String]
                switch method {
                case "pane.showDictation": path = AgentPaneComposerSetting.showDictationPath
                case "pane.setScrollToBottomOnSend": path = AgentPaneComposerSetting.scrollToBottomOnSendPath
                default: path = AgentPaneComposerSetting.showContextUsagePath
                }
                self = .composerSetting(path: path, show: show)
            } else {
                self = .unsupported(method)
            }
        case "pane.setAttachmentView":
            // The composer's Inline, Strip or Inline and Strip choice; the page writes only this key with it.
            if let view = (params?["view"] as? String).flatMap(AgentPaneAttachmentView.init(rawValue:)) {
                self = .displaySetting(path: AgentPaneComposerSetting.attachmentViewPath, value: .string(view.rawValue))
            } else {
                self = .unsupported(method)
            }
        case "pane.setComposerRing":
            // The composer ring's Context or Plan Usage choice; the page writes only this key with it.
            if let ring = (params?["ring"] as? String).flatMap(AgentPaneComposerRing.init(rawValue:)) {
                self = .displaySetting(path: AgentPaneComposerSetting.composerRingPath, value: .string(ring.rawValue))
            } else {
                self = .unsupported(method)
            }
        case "pane.setDictationSource":
            // The mic menu's source pick; the page writes only this key with it.
            if let source = (params?["source"] as? String).flatMap(AgentPaneDictationSource.init(rawValue:)) {
                self = .displaySetting(path: AgentPaneComposerSetting.dictationSourcePath, value: .string(source.rawValue))
            } else {
                self = .unsupported(method)
            }
        case "tips.state":
            // `{}` reads the records, `{id, state}` keeps one, `{claim, feature?}` asks to show a tip.
            if let tips = AgentPaneFeatureTipRequest(params) {
                self = .featureTips(tips)
            } else {
                self = .unsupported(method)
            }
        case "pane.setDisplay":
            // Only the chat's own look keys: the page can never write another setting.
            if let key = params?["key"] as? String, let path = AgentPaneDisplaySetting.writablePath(key) {
                let raw = params?["value"]
                let value = raw == nil || raw is NSNull ? nil : raw.flatMap(JSONValue.init(foundation:))
                if raw == nil || raw is NSNull || value != nil {
                    self = .displaySetting(path: path, value: value)
                } else {
                    self = .unsupported(method)
                }
            } else {
                self = .unsupported(method)
            }
        case "tab.open":
            if let kind = (params?["kind"] as? String).flatMap(AgentPaneTabKind.init(rawValue:)), kind != .agent,
               let surface = AgentPaneOpenTab.decodeSurface(params?["surface"]) {
                let text = params?["text"] as? String ?? ""
                let cwd = (params?["cwd"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(Self.maximumOpenTabText)) }
                var open = AgentPaneOpenTab(kind: kind, text: String(text.prefix(Self.maximumOpenTabText)), cwd: kind == .terminal ? cwd : nil,
                                            search: kind == .browser && params?["search"] as? Bool == true,
                                            run: kind != .terminal || params?["run"] as? Bool != false,
                                            keep: params?["keep"] as? Bool == true,
                                            profile: kind == .browser ? AgentPaneOpenTabProfile(params: params) : nil,
                                            inPlace: surface != nil || params?["inPlace"] as? Bool == true, picked: params?["pick"] as? Bool == true,
                                            beside: kind == .browser && params?["beside"] as? Bool == true)
                open.surface = surface
                // A machine that does not parse is refused, never opened as a tab of this Mac's localhost.
                if kind == .browser, params?["machine"] != nil {
                    guard let machine = AgentPaneOpenTabMachine(params: params) else { self = .unsupported(method); return }
                    open.machine = machine
                }
                if kind == .terminal {
                    open.cloudTerminal = AgentPaneOpenTabMachine.terminalName(params: params)
                    open.cloudProgram = AgentPaneOpenTabMachine.terminalProgram(params: params)
                }
                self = .openTab(open)
            } else {
                self = .unsupported(method)
            }
        case "run.attach":
            self = AgentPaneRunAttach(params: params ?? [:]).map(AgentPaneRequest.runAttach) ?? .invalidRunAttach
        case "account.add":
            self = AgentPaneAddAccount(params: params).map(AgentPaneRequest.addAccount) ?? .unsupported(method)
        case "shell.read":
            if let id = Self.shellID(params), let after = (params?["after"] as? NSNumber)?.intValue, after >= 0 {
                self = .shellRead(id: id, after: after)
            } else {
                self = .unsupported(method)
            }
        case "shell.stop":
            if let id = Self.shellID(params) { self = .shellStop(id: id) } else { self = .unsupported(method) }
        case "readAloud.speak", "readAloud.stop":
            self = AgentPaneReadAloud.Command(method: method, params: params).map(AgentPaneRequest.readAloud) ?? .unsupported(method)
        case "nowPlaying.command":
            if let command = AgentPaneNowPlaying.Command(params) { self = .nowPlaying(command) } else { self = .unsupported(method) }
        case "newTab.remember":
            // One input (R86): the agent pick, and the model picked on it in `folder`.
            if let agent = params?["agent"] as? String, !agent.isEmpty, agent.count <= 128 {
                let model = (params?["model"] as? String).flatMap { !$0.isEmpty && $0.count <= 256 ? $0 : nil }
                let folder = (params?["folder"] as? String).flatMap { !$0.isEmpty && $0.count <= 4096 ? $0 : nil }
                var pick = AgentPaneRememberedPick(agent: agent, model: model, folder: folder)
                // A pick for a Cloud machine: Cloud's own last pick, apart from this Mac's.
                pick.forCloud = params?["place"] as? String == "cloud"
                // A started chat's pick (`scope: "harness"`): that harness's own last choice only, never the
                // next New Tab's agent (cmux#74125).
                pick.harnessOnly = !pick.forCloud && params?["scope"] as? String == "harness"
                if pick.forCloud {
                    pick.effort = (params?["effort"] as? String).flatMap { !$0.isEmpty && $0.count <= 128 ? $0 : nil }
                }
                self = .rememberNewTab(pick)
            } else if let started = params?["started"] as? String, started.hasPrefix("/"), started.count <= 4096 {
                // The project of a chat the person picked and started (a page choice like the agent pick).
                var pick = AgentPaneRememberedPick(agent: "")
                pick.started = started
                self = .rememberNewTab(pick)
            } else if let cloud = params?["cloudStarted"] as? String, AgentPaneRememberedPick.isCloudPick(cloud) {
                // The folder or repository of a Cloud chat the person started (Cloud's own default, cmux#53226).
                var pick = AgentPaneRememberedPick(agent: "")
                pick.cloudStarted = cloud
                self = .rememberNewTab(pick)
            } else if let mode = AgentPaneRememberedPick.NewChatMode(params?["newChatMode"]) {
                // A permission mode picked for a new chat (newChatMode.ts): kept past the launch.
                var pick = AgentPaneRememberedPick(agent: "")
                pick.newChatMode = mode
                self = .rememberNewTab(pick)
            } else if let repo = AgentPaneLastPicks.AddedRepo(params?["addedRepo"]) {
                // A GitHub repository added as a project (addedRepos.ts): the folder menu lists it past the launch.
                var pick = AgentPaneRememberedPick(agent: "")
                pick.addedRepo = repo
                self = .rememberNewTab(pick)
            } else if params?["harnessHint"] as? String == "dismissed" {
                // Integrate a harness dismissed for good (a page choice like the agent pick).
                var pick = AgentPaneRememberedPick(agent: "")
                pick.dismissesHarnessHint = true
                self = .rememberNewTab(pick)
            } else {
                self = .unsupported(method)
            }
        case "cloud.forkFirst":
            if let fork = AgentPaneForkFirst(params: params) { self = .cloudForkFirst(fork) } else { self = .unsupported(method) }
        case "cloud.plan.subscribe":
            // Only the plans the cards may name; anything else is refused here.
            if let plan = params?["plan"] as? String, AgentPaneCloudMachines.Plan.subscribable.contains(plan) { self = .cloudPlanSubscribe(plan: plan) } else { self = .unsupported(method) }
        case "cloud.setUp":
            let environment = params?["environment"] as? String
            guard params?["environment"] == nil || environment.map(CloudSetup.isConnectionID) == true else {
                self = .unsupported(method)
                return
            }
            // A start supplies its key. The picker's setup supplies only the action and family, with optional placement.
            let machine = params?["machine"] as? String
            let key = params?["key"] as? String
            if key.map({ UUID(uuidString: $0) != nil }) ?? (params?["key"] == nil), let action = params?["action"] as? String,
               CloudSetup.Action(rawValue: action) != nil, let family = params?["family"] as? String, CloudSetup.isSetupFamily(family),
               params?["machine"] == nil || machine.map(CloudSetup.isConnectionID) == true {
                self = .cloudSetUp(key: key, action: action, family: family, machine: machine, environment: environment)
            } else { self = .unsupported(method) }
        case "cloud.setup.state":
            let environment = params?["environment"] as? String
            guard params?["environment"] == nil || environment.map(CloudSetup.isConnectionID) == true else {
                self = .unsupported(method)
                return
            }
            let machine = (params?["machine"] as? String).flatMap { CloudSetup.isConnectionID($0) ? $0 : nil }
            self = .cloudSetupState(machine: machine, environment: environment)
        case "cloud.connect":
            let environment = params?["environment"] as? String
            guard params?["environment"] == nil || environment.map(CloudSetup.isConnectionID) == true else {
                self = .unsupported(method)
                return
            }
            // The picker lists catalog families even when the Cloud gateway cannot run them yet.
            if let family = params?["family"] as? String, CloudSetup.isConnectionID(family) {
                let machine = params?["machine"] as? String
                if params?["machine"] == nil || machine.map(CloudSetup.isConnectionID) == true {
                    self = .cloudConnect(family: family, machine: machine, environment: environment)
                } else {
                    self = .unsupported(method)
                }
            } else {
                self = .unsupported(method)
            }
        case "cloud.setupState": self = .cloudPickerSetupState
        case "cloud.startChat": self = AgentPaneCloudStart(params: params).map(Self.cloudStartChat) ?? .unsupported(method)
        case "cloud.repickChat": self = AgentPaneCloudRepick(params: params).map(Self.cloudRepickChat) ?? .unsupported(method)
        case "cloud.answerStart": self = AgentPaneCloudAnswer(params: params).map(Self.cloudAnswerStart) ?? .unsupported(method)
        case "cloud.inference.consent": self = AgentPaneInferenceConsent(params: params).map(Self.cloudInferenceConsent) ?? .unsupported(method)
        case "share.op":
            // As `action.run`: a `session` that is there must be a usable id, never dropped.
            let session = params?["session"].map { $0 as? String }
            if let op = AgentPaneShareOp(params: params), session.map({ $0.map { !$0.isEmpty && $0.count <= 256 } ?? false }) ?? true {
                self = .shareOp(op, session: session ?? nil)
            } else {
                self = .unsupported(method)
            }
        case "chat.attach.dropped":
            if let kind = (params?["kind"] as? String).flatMap(AgentPaneDroppedPaths.Kind.init(rawValue:)),
               let names = params?["names"] as? [String], !names.isEmpty,
               names.allSatisfy(AgentPaneDroppedPaths.isAskedName) {
                // The page's `Date.now()` when it took the gesture (ms); absent from an older page.
                let gestureAt = (params?["gestureAt"] as? NSNumber).map { $0.doubleValue / 1000 }.flatMap { $0.isFinite ? $0 : nil }
                self = .attachDropped(kind, names: names, gestureAt: gestureAt)
            } else {
                self = .unsupported(method)
            }
        case "chat.attach.source":
            if let kind = (params?["kind"] as? String).flatMap(AgentPaneDroppedPaths.Kind.init(rawValue:)),
               let names = params?["names"] as? [String], !names.isEmpty,
               names.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }) {
                // The page's `Date.now()` when it took the gesture (ms); absent from an older page.
                let gestureAt = (params?["gestureAt"] as? NSNumber).map { $0.doubleValue / 1000 }.flatMap { $0.isFinite ? $0 : nil }
                self = .attachSource(kind, names: names, gestureAt: gestureAt)
            } else {
                self = .unsupported(method)
            }
        case "attachment.sourceIcon":
            if let bundleId = params?["bundleId"] as? String, AttachmentSource.isBundleId(bundleId) { self = .attachmentSourceIcon(bundleId) }
            else { self = .unsupported(method) }
        case "harness.symbol":
            if let name = params?["name"] as? String, HarnessSymbolImages.isSymbolName(name) { self = .harnessSymbol(name) }
            else { self = .unsupported(method) }
        case "folder.complete":
            if let path = params?["path"] as? String, AgentPaneFolderCompletion.isWellFormed(path) { self = .completeFolder(path) }
            else { self = .unsupported(method) }
        case "chats.page": self = .chatsPage(AgentPaneChatsQuery(params: params))
        case "pane.action":
            if params?["id"] as? String == AgentPaneModel.previewAction {
                self = Self.preview(params, method: method)
            } else if let id = params?["id"] as? String, !id.isEmpty, id.count <= 128 {
                let cwd = (params?["cwd"] as? String).flatMap(Self.headerFolder)
                let toggle = params?["mode"] as? String == "toggle"
                if id == AgentPaneModel.diffAction, let turn = AgentPaneDiffTurn(params: params?["turn"]) {
                    self = .diffTurn(turn, cwd: cwd, toggle: toggle)
                } else if id == AgentPaneModel.diffAction, let patch = AgentPaneDiffPatch(params: params?["patch"]) {
                    self = .diffPatch(patch, cwd: cwd, toggle: toggle)
                } else {
                    self = .paneAction(id, cwd: cwd, toggle: toggle)
                }
            } else {
                self = .unsupported(method)
            }
        case "pane.sessionInfo":
            let info = params?["info"]
            if info == nil || info is NSNull { self = .sessionInfo(nil) }
            else if let model = AgentPaneSessionInfoModel.decode(info) { self = .sessionInfo(model) }
            else { self = .unsupported(method) }
        case "pane.sessionInfo.overlays":
            if let rects = AgentPaneSessionInfoOverlay.decode(params?["rects"]) { self = .sessionInfoOverlays(rects) }
            else { self = .unsupported(method) }
        case "pane.sessionInfo.pinch":
            if let pinch = AgentPaneSessionInfoPinch.decode(params) { self = .sessionInfoPinch(pinch) }
            else { self = .unsupported(method) }
        case "pane.toastAvoidance":
            if let rects = AgentPaneSessionInfoOverlay.decode(params?["rects"]), rects.count <= 1 { self = .toastAvoidance(rects.first) }
            else { self = .unsupported(method) }
        case "pane.glass":
            if let surfaces = AgentPaneHostGlassSurface.decode(params?["surfaces"], zoom: params?["zoom"]) { self = .hostGlass(surfaces) }
            else { self = .unsupported(method) }
        case "pane.tabRowTools.set":
            if let tools = AgentPaneTabRowTools.list(params?["tools"]) { self = .tabRowToolsSet(tools) }
            else { self = .unsupported(method) }
        case "pane.setQuickActions":
            if let list = AgentPaneQuickAction.list(params?["quickActions"]) { self = .setQuickActions(list) }
            else { self = .unsupported(method) }
        case "chat.subagentPane":
            if let id = params?["subagent"] as? String, !id.isEmpty, id.count <= 256 {
                // `title`: the subagent's own name, which its pane's tab shows (SubagentTabTitles).
                self = .subagentPane(id, focus: params?["focus"] as? Bool == true, title: params?["title"] as? String, tone: params?["tone"] as? Int,
                                     mark: SubagentTabTitles.mark(params?["mark"]))
            } else { self = .unsupported(method) }
        case "chat.subagentShown":
            let id = params?["subagent"] as? String
            if let id, id.isEmpty || id.count > 256 { self = .unsupported(method) } else {
                self = .subagentShown(id, title: id == nil ? nil : params?["title"] as? String, tone: id == nil ? nil : params?["tone"] as? Int,
                                      facts: id == nil ? nil : SubagentTabFacts(params), mark: id == nil ? nil : SubagentTabTitles.mark(params?["mark"]))
            }
        case "chat.subagentBack":
            self = .subagentBack
        case "chat.processTerminal":
            if let id = params?["toolCallId"] as? String, AgentPaneProcessViewer.isToken(id) { self = .processTerminal(toolCall: id) } else { self = .unsupported(method) }
        case "chat.newHere":
            if let cwd = (params?["cwd"] as? String).flatMap(Self.headerFolder) { self = .newChatHere(cwd) } else { self = .unsupported(method) }
        case AgentPaneTryAnotherApproach.method:
            self = AgentPaneTryAnotherApproach(params: params).map(AgentPaneRequest.tryAnotherApproach) ?? .unsupported(method)
        case AgentPaneModel.cloudFolderAddMethod:
            self = .cloudFolderAdd
        case AgentPaneCloudTurnRewind.checkpointMethod, AgentPaneCloudTurnRewind.rewindMethod:
            self = AgentPaneCloudTurnRewind(method: method, params: params).map(AgentPaneRequest.cloudTurnRewind) ?? .unsupported(method)
        case "chat.openTab":
            if let id = params?["sessionId"] as? String, !id.isEmpty, id.count <= 256 { self = .chatTab(id, AgentForkDestination(placement: params?["placement"] as? String)) } else { self = .unsupported(method) }
        case "chat.asks.open":
            if let id = params?["sessionId"] as? String, !id.isEmpty, id.count <= 256, let place = AgentPaneAskPlace(params?["where"]), let there = AgentPaneAskThere(params) { self = .asksOpen(id, place, there) } else { self = .unsupported(method) }
        case "chat.attention.open":
            if let id = params?["tabId"] as? String, !id.isEmpty, id.utf8.count <= AgentPaneAttentionTabs.maximumTabID { self = .attentionOpen(id) } else { self = .unsupported(method) }
        case "chat.asks.answer":
            if let ask = AgentPaneAskAnswer(params) { self = .asksAnswer(ask) } else { self = .unsupported(method) }
        case "chat.upload":
            if let files = AgentPaneUpload.files(params) { self = .upload(files) } else { self = .unsupported(method) }
        case "chat.upload.begin", "chat.upload.chunk", "chat.upload.finish", "chat.upload.cancel":
            self = Self.uploadStage(method, params)
        case "chat.toolCard.respond":
            if let answer = AgentPaneToolCard.answer(params) { self = .toolCard(card: answer.card, action: answer.action, value: answer.value) } else { self = .unsupported(method) }
        case "chat.computerUsePreview":
            if let action = AgentPaneComputerUsePreview.action(params) { self = .computerUsePreview(action) } else { self = .unsupported(method) }
        case "shortcut.edit":
            if let kind = (params?["kind"] as? String).flatMap(AgentPaneTabKind.init(rawValue:)) {
                self = .editShortcut(kind)
            } else {
                self = .unsupported(method)
            }
        case "file.open":
            if let path = params?["path"] as? String, !path.isEmpty,
               let raw = params?["where"] as? String, let target = AgentPaneFileTarget(rawValue: raw) {
                self = .openFile(path: path, target: target)
            } else {
                self = .unsupported(method)
            }
        case "browser.open":
            if let text = params?["url"] as? String, text.count <= Self.maximumOpenTabText,
               let url = URL(string: text), url.isAgentPanePreview {
                self = .openPreview(url)
            } else {
                self = .unsupported(method)
            }
        case "quick.startInBackground":
            self = AgentPaneQuickStart(params: params).map(AgentPaneRequest.quickStartInBackground) ?? .unsupported(method)
        case "turn.undo": self = AgentPaneTurnUndo(params: params).map(AgentPaneRequest.turnUndo) ?? .invalidTurnUndo
        case "git.stage", "git.unstage", "git.stageHunk", "git.unstageHunk":
            self = .gitStage(AgentPaneGitStage(method: method, params: params))
        case "git.pullRequest": self = .gitPullRequest(AgentPaneGitPullRequest(params: params))
        case "project.instructions": self = .projectInstructions(AgentPaneProjectInstructions(params: params))
        case "project.addFiles": self = .projectAddFiles(AgentPaneProjectInstructions(params: params))
        case "git.diff", "git.status", "file.search", "git.checkpoint.diff", "git.worktree.setup":
            if let git = AgentPaneGitRequest(method: method, params: params) {
                self = .git(git)
            } else {
                self = .invalidGit(method)
            }
        case "git.commit", "git.push", "git.worktree.create", "git.worktree.apply", "git.worktree.remove",
             "git.worktree.setup.run":
            self = AgentPaneGitWrite(method: method, params: params).map(AgentPaneRequest.gitWrite) ?? .invalidGit(method)
        case "transport.gesture":
            var refusal: String?
            let intent = AgentPaneGestureIntent(gestureParams: params, refusal: &refusal)
            self = .transportGesture(intent, method: AgentPaneGestureIntent.method(gestureParams: params), refusal: refusal)
        case "transport.send":
            if let connection = params?["connection"] as? Int, let frames = params?["frames"] as? [String],
               !frames.isEmpty, frames.count <= Self.maximumSendFrames {
                self = .transportSend(connection: connection, frames: frames)
            } else {
                self = .unsupported(method)
            }
        case "transport.ack":
            if let connection = params?["connection"] as? Int, let seq = params?["seq"] as? Int {
                self = .transportAck(connection: connection, seq: seq, inputPending: params?["inputPending"] as? Bool ?? false)
            } else {
                self = .unsupported(method)
            }
        case "externalAccess.openSettings":
            if let params, let raw = params["kind"] as? String, let kind = AgentPaneExternalAccessKind(rawValue: raw),
               Set(params.keys) == ["kind"] {
                self = .externalAccessOpenSettings(kind)
            } else {
                self = .unsupported(method)
            }
        case _ where AgentPaneEnvironmentRequest.methods.contains(method):
            self = AgentPaneEnvironmentRequest(method: method, params: params).map(AgentPaneRequest.environment) ?? .unsupported(method)
        case _ where AgentPaneCloudMachineRequest.methods.contains(method):
            self = AgentPaneCloudMachineRequest(method: method, params: params).map(AgentPaneRequest.cloudMachine) ?? .unsupported(method)
        case _ where AgentPaneReplyRequest.methods.contains(method):
            self = AgentPaneReplyRequest(method: method, params: params).map(AgentPaneRequest.reply) ?? .unsupported(method)
        default:
            self = .unsupported(method)
        }
    }
}
