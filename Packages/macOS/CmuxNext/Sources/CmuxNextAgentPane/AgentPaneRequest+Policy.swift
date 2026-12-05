internal import CCmuxAgentPanePolicyFFI
import CmuxNextDictation
import Foundation

/// The page requests whose checks Rust owns (cmux-agent-pane-policy `page_request`, page_request.rs):
/// Swift asks it and only builds the case from its answer, `{case, ...fields}`. `nil` when the method
/// is not Rust's (`{"case": null}`) or the body cannot be asked; ``AgentPaneRequest/init(body:)``
/// then decodes it itself.
/// Only the methods ``AgentPaneRequest/init(body:)`` lists as Rust's come here; `transport.send` and
/// `transport.ack` (every frame batch) stay decoded in Swift.
extension AgentPaneRequest {
    nonisolated static func policyDecoded(method: String, params: [String: Any]?) -> AgentPaneRequest? {
        let request: [String: Any] = ["method": method, "params": params ?? NSNull()]
        guard JSONSerialization.isValidJSONObject(request), let body = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let code = body.withUnsafeBytes { raw in
            cmux_agent_pane_policy_call(nil, "page_request", raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        guard code == 0, let bytes = out.ptr, out.len > 0,
              let answer = (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any],
              let name = answer["case"] as? String else { return nil }
        return Self(policyCase: name, answer, method: method, params: params)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private nonisolated init(policyCase name: String, _ a: [String: Any], method: String, params: [String: Any]?) {
        let text = { (key: String) in a[key] as? String ?? "" }
        let flag = { (key: String) in a[key] as? Bool ?? false }
        let int = { (key: String) in (a[key] as? NSNumber)?.intValue ?? 0 }
        let double = { (key: String) in (a[key] as? NSNumber)?.doubleValue ?? 0 }
        let date = { (key: String) in Date(timeIntervalSince1970: double(key) / 1_000) }
        switch name {
        case "ready": self = .ready
        case "reconnect": self = .reconnect
        case "missingChat": self = .missingChat(session: text("session"), reason: text("reason"))
        case "persistSession": self = .persistSession(text("id"))
        case "cloudStartQueue": self = .cloudStartQueue(text("text"))
        case "unsentDraft": self = .unsentDraft(text("text"))
        case "newChatLeftover": self = .newChatLeftover(text("text"))
        case "newChatLeftoverTaken": self = .newChatLeftoverTaken(text("text"))
        case "checkpointAvailability": self = .checkpointAvailability(flag("available"))
        case "composerFilled": self = .composerFilled(flag("filled"))
        case "commandAvailability": self = .commandAvailability(a["commands"] as? [String] ?? [])
        case "framePacing": self = .framePacing(a["intervals"] as? [Double] ?? [])
        case "remoteControl": self = .remoteControl(on: flag("on"))
        case "paneNoticeAction": self = .paneNoticeAction(id: text("id"))
        case "clientReady": self = .clientReady(flag("ready"))
        case "painted":
            self = .painted(fromKeptTail: flag("fromKeptTail"), settled: flag("settled"), copy: flag("copy"), live: flag("live"),
                            newTabDrawn: params?["newTabDrawn"] as? Bool)
        case "renderFailed": self = .renderFailed
        case "inputEchoed": self = .inputEchoed(at: date("epochMs"))
        case "composerMark":
            self = .composerMark(.init(kind: text("kind"), milliseconds: double("ms"), drawn: a["drawn"] as? Bool ?? true, count: int("count"), bytes: int("bytes"), via: text("via"), sendEnabled: flag("sendEnabled")))
        case "launchSettle":
            self = .launchSettle(settledAt: date("epochMs"), maxMovePx: double("maxMovePx"), element: text("element"), shifts: int("shifts"))
        case "renderRate": self = .renderRate(flag("full"))
        case "typeAhead": self = .typeAhead(text("text"))
        case "harnessUpdate": self = .harnessUpdate(ids: a["ids"] as? [String] ?? [], each: flag("each"))
        case "restartAcpmux": self = .restartAcpmux
        case "harnessRestart": self = .harnessRestart
        case "shellRun": self = .shellRun(command: text("command"), cwd: a["cwd"] as? String)
        case "shellComplete": self = .shellComplete(line: text("line"), cwd: a["cwd"] as? String)
        case "newTabInputReady": self = .newTabInputReady(text("token"))
        case "touched": self = .touched
        case "newTabContext": self = .newTabContext
        case "newTabCloudPick": self = .newTabCloudPick
        case "newTabWarm": self = .newTabWarm(text("warm"))
        case "editNewTabTemplate": self = .editNewTab(.template(text("template")))
        case "jump": self = AgentPaneJumpTarget(rawValue: text("target")).map { .jump($0, id: text("id")) } ?? .unsupported(method)
        case "browseProject": self = .browseProject
        case "sandboxState": self = .sandboxState(wait: flag("wait"))
        case "cloudHandoffTurn": self = .cloudHandoffTurn(sessionId: text("sessionId"))
        case "cloudSignInCancel": self = .cloudSignInCancel(expired: flag("expired"))
        case "cloudSignIn": self = .cloudSignIn(key: text("key"))
        case "sandboxRun": self = .sandboxRun(task: text("task"), agent: a["agent"] as? String, key: text("key"))
        case "chooseFolder": self = .chooseFolder
        case "chooseChatFolder": self = .chooseChatFolder
        case "shareMachineWithMe": self = .shareMachineWithMe
        case "chooseAttachments": self = .chooseAttachments
        case "attachExternal": self = .attachExternal
        case "useFolder": self = .useFolder(text("cwd"), confirm: flag("confirm"))
        case "listProjects": self = .listProjects(a["query"] as? String)
        case "agentAvatar": self = .agentAvatar(text("sessionId"))
        case "setAgentAvatar": self = .setAgentAvatar(text("sessionId"))
        case "removeAgentAvatar": self = .removeAgentAvatar(text("sessionId"))
        case "miniSubject": self = .miniSubject
        case "showInMini": self = .showInMini(a["sessionId"] as? String)
        case "chiefFace": self = .chiefFace(text("chief"))
        case "projectIcon": self = .projectIcon(text("cwd"))
        case "openChat": self = .openChat(text("key"))
        case "openChatInTerminal": self = .openChatInTerminal(text("key"))
        case "watchChat": self = .watchChat(text("key"))
        case "resumeChat": self = .resumeChat(text("ref"))
        case "appAction": self = .appAction(text("id"))
        case "moveToMachine": self = .moveToMachine(text("machine"), session: text("session"))
        case "tabState": self = .tabState(refresh: flag("refresh"), terminalSwitch: flag("terminalSwitch"))
        case "tabRowTools": self = .tabRowTools(width: double("width"), need: (a["need"] as? NSNumber)?.doubleValue)
        case "toast": self = .toast(message: text("message"), isError: flag("isError"), group: a["group"] as? String)
        case "copyText": self = .copyText(text("text"))
        case "customizationsMenu": self = .customizationsMenu(x: double("x"), y: double("y"))
        case "tabRowToolsOpenMenu": self = .tabRowToolsOpenMenu(id: text("id"), menuItemID: a["menuItemID"] as? String)
        case "btwInline": self = .btwInline(question: text("question"), sessionId: text("sessionId"))
        case "sideChat": self = .sideChat(text("sessionId"), splitRight: flag("splitRight"))
        case "offerOpen": self = .offerOpen(text("sessionId"), sender: flag("sender"))
        case "openCloudPreview": self = .openCloudPreview(port: int("port"))
        case "editorsList": self = .editorsList
        case "quickDismiss": self = .quickDismiss
        case "quickOpenInWindow": self = .quickOpenInWindow(sessionId: a["sessionId"] as? String)
        case "quickSetOnTop": self = .quickSetOnTop(flag("onTop"))
        case "quickSetCollapsed": self = .quickSetCollapsed(flag("collapsed"))
        case "quickFloatingState": self = .quickFloatingState
        case "quickContext": self = .quickContext
        case "composerCapture": self = .composerCapture(mode: a["mode"] as? String)
        case "githubRepository": self = .githubRepository(cwd: text("cwd"))
        case "invalidGit": self = .invalidGit(method)
        case "transportOpen": self = .transportOpen
        case "transportGestureRelease": self = .transportGestureRelease
        case "transportSend": self = .transportSend(connection: int("connection"), frames: a["frames"] as? [String] ?? [])
        case "transportClose": self = .transportClose(connection: int("connection"))
        case "transportAck": self = .transportAck(connection: int("connection"), seq: int("seq"), inputPending: flag("inputPending"))
        case "dictation":
            switch text("command") {
            case "toggle": self = .dictation(.toggle)
            case "start": self = .dictation(.start)
            case "stop": self = .dictation(.stop)
            case "cancel": self = .dictation(.cancel)
            default: self = .unsupported(method)
            }
        case "dictationHandoff": self = .dictationHandoff
        case "dictationSources": self = .dictationSources
        case "dictationRecordAudio": self = .dictation(.recordAudio(flag("enabled")))
        case "dictationRecordingUpload": self = .dictationRecordingUpload(path: text("path"))
        case "dictationRecordingCancel": self = .dictationRecordingCancel(path: text("path"))
        case "dictationOpenSettings":
            self = DictationPermission(rawValue: text("permission")).map { .dictation(.openSettings($0)) } ?? .unsupported(method)
        case "runAction":
            self = .runAction(text("id"), session: a["session"] as? String, environment: a["environment"] as? String,
                              handoff: a["handoff"] as? String, app: a["app"] as? String, repo: a["repo"] as? String,
                              returnTo: a["returnTo"] as? String, org: a["org"] as? String, mode: a["mode"] as? String,
                              queued: (a["queued"] as? NSNumber)?.intValue, hasDraft: a["hasDraft"] as? Bool,
                              sessions: a["sessions"] as? [String], priority: a["priority"] as? String)
        default: self = .unsupported(method)
        }
    }
}
