internal import CCmuxAgentPanePolicyFFI
import CmuxNextDictation
import Foundation

/// The page requests whose checks Rust owns (cmux-agent-pane-policy `page_request`, page_request.rs):
/// Swift asks it and only builds the case from its answer, `{case, ...fields}`. `nil` when the method
/// is not Rust's (`{"case": null}`) or the body cannot be asked; ``AgentPaneRequest/init(body:)``
/// then decodes it itself.
/// Only the methods ``AgentPaneRequest/init(body:)`` lists as Rust's come here; `transport.send` and
/// `transport.ack` (every frame batch) stay decoded in Swift.
struct AgentPaneRequestPolicy {
    nonisolated func decode(method: String, params: [String: Any]?) -> AgentPaneRequest? {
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
        return decodeCase(name, answer, method: method, params: params)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private nonisolated func decodeCase(_ name: String, _ a: [String: Any], method: String, params: [String: Any]?) -> AgentPaneRequest {
        var result: AgentPaneRequest
        let text = { (key: String) in a[key] as? String ?? "" }
        let flag = { (key: String) in a[key] as? Bool ?? false }
        let int = { (key: String) in (a[key] as? NSNumber)?.intValue ?? 0 }
        let double = { (key: String) in (a[key] as? NSNumber)?.doubleValue ?? 0 }
        let date = { (key: String) in Date(timeIntervalSince1970: double(key) / 1_000) }
        switch name {
        case "ready": result = .ready
        case "reconnect": result = .reconnect
        case "missingChat": result = .missingChat(session: text("session"), reason: text("reason"))
        case "persistSession": result = .persistSession(text("id"))
        case "unsentDraft": result = .unsentDraft(text("text"))
        case "newChatLeftover": result = .newChatLeftover(text("text"))
        case "newChatLeftoverTaken": result = .newChatLeftoverTaken(text("text"))
        case "checkpointAvailability": result = .checkpointAvailability(flag("available"))
        case "composerFilled": result = .composerFilled(flag("filled"))
        case "commandAvailability": result = .commandAvailability(a["commands"] as? [String] ?? [])
        case "framePacing": result = .framePacing(a["intervals"] as? [Double] ?? [])
        case "remoteControl": result = .remoteControl(on: flag("on"))
        case "paneNoticeAction": result = .paneNoticeAction(id: text("id"))
        case "clientReady": result = .clientReady(flag("ready"))
        case "painted":
            result = .painted(fromKeptTail: flag("fromKeptTail"), settled: flag("settled"), copy: flag("copy"), live: flag("live"),
                            newTabDrawn: params?["newTabDrawn"] as? Bool, boot: params?["boot"] as? Bool ?? false)
        case "renderFailed": result = .renderFailed
        case "inputEchoed": result = .inputEchoed(at: date("epochMs"))
        case "launchSettle":
            result = .launchSettle(settledAt: date("epochMs"), maxMovePx: double("maxMovePx"), element: text("element"), shifts: int("shifts"))
        case "renderRate": result = .renderRate(flag("full"))
        case "typeAhead": result = .typeAhead(text("text"))
        case "harnessUpdate": result = .harnessUpdate(ids: a["ids"] as? [String] ?? [], each: flag("each"))
        case "restartAcpmux": result = .restartAcpmux
        case "harnessRestart": result = .harnessRestart
        case "shellRun": result = .shellRun(command: text("command"), cwd: a["cwd"] as? String)
        case "shellComplete": result = .shellComplete(line: text("line"), cwd: a["cwd"] as? String)
        case "newTabInputReady": result = .newTabInputReady(text("token"))
        case "touched": result = .touched
        case "newTabViewShown": result = .newTabViewShown(flag("shown"))
        case "newTabContext": result = .newTabContext
        case "newTabCloudPick": result = .newTabCloudPick
        case "newTabWarm": result = .newTabWarm(text("warm"))
        case "editNewTabTemplate": result = .editNewTab(.template(text("template")))
        case "jump": result = AgentPaneJumpTarget(rawValue: text("target")).map { .jump($0, id: text("id")) } ?? .unsupported(method)
        case "browseProject": result = .browseProject
        case "sandboxState": result = .sandboxState(wait: flag("wait"))
        case "cloudSignInCancel": result = .cloudSignInCancel(expired: flag("expired"))
        case "cloudSignIn": result = .cloudSignIn(key: text("key"))
        case "sandboxRun": result = .sandboxRun(task: text("task"), agent: a["agent"] as? String, key: text("key"))
        case "chooseFolder": result = .chooseFolder
        case "chooseChatFolder": result = .chooseChatFolder
        case "shareMachineWithMe": result = .shareMachineWithMe
        case "chooseAttachments": result = .chooseAttachments
        case "attachExternal": result = .attachExternal
        case "useFolder": result = .useFolder(text("cwd"), confirm: flag("confirm"))
        case "listProjects": result = .listProjects(a["query"] as? String)
        case "agentAvatar": result = .agentAvatar(text("sessionId"))
        case "setAgentAvatar": result = .setAgentAvatar(text("sessionId"))
        case "removeAgentAvatar": result = .removeAgentAvatar(text("sessionId"))
        case "chiefFace": result = .chiefFace(text("chief"))
        case "projectIcon": result = .projectIcon(text("cwd"))
        case "openChat": result = .openChat(text("key"))
        case "openChatInTerminal": result = .openChatInTerminal(text("key"))
        case "watchChat": result = .watchChat(text("key"))
        case "resumeChat": result = .resumeChat(text("ref"))
        case "appAction": result = .appAction(text("id"))
        case "moveToMachine": result = .moveToMachine(text("machine"), session: text("session"))
        case "tabState": result = .tabState(refresh: flag("refresh"), terminalSwitch: flag("terminalSwitch"))
        case "tabRowTools": result = .tabRowTools(width: double("width"), need: (a["need"] as? NSNumber)?.doubleValue)
        case "toast": result = .toast(message: text("message"), isError: flag("isError"), group: a["group"] as? String)
        case "copyText": result = .copyText(text("text"))
        case "customizationsMenu": result = .customizationsMenu(x: double("x"), y: double("y"))
        case "tabRowToolsOpenMenu": result = .tabRowToolsOpenMenu(id: text("id"), menuItemID: a["menuItemID"] as? String)
        case "btwInline": result = .btwInline(question: text("question"), sessionId: text("sessionId"))
        case "sideChat": result = .sideChat(text("sessionId"), splitRight: flag("splitRight"))
        case "offerOpen": result = .offerOpen(text("sessionId"), sender: flag("sender"))
        case "openCloudPreview": result = .openCloudPreview(port: int("port"))
        case "editorsList": result = .editorsList
        case "quickDismiss": result = .quickDismiss
        case "quickOpenInWindow": result = .quickOpenInWindow(sessionId: a["sessionId"] as? String)
        case "quickSetOnTop": result = .quickSetOnTop(flag("onTop"))
        case "quickSetCollapsed": result = .quickSetCollapsed(flag("collapsed"))
        case "quickFloatingState": result = .quickFloatingState
        case "quickContext": result = .quickContext
        case "composerCapture": result = .composerCapture(mode: a["mode"] as? String)
        case "githubRepository": result = .githubRepository(cwd: text("cwd"))
        case "invalidGit": result = .invalidGit(method)
        case "transportOpen": result = .transportOpen
        case "transportGestureRelease": result = .transportGestureRelease
        case "transportSend": result = .transportSend(connection: int("connection"), frames: a["frames"] as? [String] ?? [])
        case "transportClose": result = .transportClose(connection: int("connection"))
        case "transportAck": result = .transportAck(connection: int("connection"), seq: int("seq"), inputPending: flag("inputPending"))
        case "dictation":
            switch text("command") {
            case "toggle": result = .dictation(.toggle)
            case "start": result = .dictation(.start)
            case "stop": result = .dictation(.stop)
            case "cancel": result = .dictation(.cancel)
            default: result = .unsupported(method)
            }
        case "dictationHandoff": result = .dictationHandoff
        case "dictationSources": result = .dictationSources
        case "dictationRecordAudio": result = .dictation(.recordAudio(flag("enabled")))
        case "dictationRecordingUpload": result = .dictationRecordingUpload(path: text("path"))
        case "dictationRecordingCancel": result = .dictationRecordingCancel(path: text("path"))
        case "dictationOpenSettings":
            result = DictationPermission(rawValue: text("permission")).map { .dictation(.openSettings($0)) } ?? .unsupported(method)
        case "runAction":
            result = .runAction(text("id"), session: a["session"] as? String, environment: a["environment"] as? String,
                              handoff: a["handoff"] as? String, app: a["app"] as? String, repo: a["repo"] as? String,
                              returnTo: a["returnTo"] as? String, org: a["org"] as? String, mode: a["mode"] as? String,
                              queued: (a["queued"] as? NSNumber)?.intValue, hasDraft: a["hasDraft"] as? Bool,
                              sessions: a["sessions"] as? [String], priority: a["priority"] as? String,
                              section: a["section"] as? String)
        default: result = .unsupported(method)
        }
        return result
    }
}
