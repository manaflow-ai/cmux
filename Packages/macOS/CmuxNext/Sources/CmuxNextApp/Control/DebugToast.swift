import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextImportCards
import CmuxNextSettings

#if DEBUG || CMUX_BENCH_HOOKS
/// `debug.toast`: the toasts of every window, for automation (R96), through
/// the paths a person takes.
/// - `{}` lists each window's toasts (id, message, action title, undo).
/// - `{perform: "<action id>", target_kind?, target_id?, arguments?: {name: string | bool | number}}`
///   runs the action as a person's menu or palette run (`origin: user`), so
///   it gets the questions and the undo toast a person gets; it never
///   answers a question (`debug.dialog` refuses the user-only ones).
/// - `{undo: true, window?}` runs the newest undo toast of the window (the
///   active one by default) as Cmd-Z does.
/// - `{press: "<toast id>", window?}` runs the action of the newest toast
///   with that id, as its button does.
/// - `{close: "<toast id>", window?}` closes the newest toast with that id,
///   as its close button does.
/// - `{stop_all: {<chief.stop {all} answer>}, window?}` shows the Stop all
///   agents toast for that answer, decoded as the daemon's is, until closed
///   (captures of the toast with no Chief or subagents to stop).
/// - `{classic_toast: "before" | "short" | "action", window?}`: a classic import toast variant (`CmuxToast.classicImportGallery`).
/// - `{show: {id, message, tone?, seconds?}, window?}`: a plain notice toast (`terminal.selectionHint` with no drag) for `seconds` (6); `tone` is a ``CmuxToastTone`` (`working` waits for its result).
/// Every reply also has `undo_steps` (sidebar and pin undo steps so far) and `notices` (each toast's JSON line, `CmuxToastNotice`).
@MainActor
enum DebugToast {
    static func run(_ params: [String: JSONValue], _ services: AppServices) -> JSONValue {
        var result: [String: JSONValue] = [:]
        if let id = params["perform"]?.stringValue {
            let target = params["target_kind"]?.stringValue.flatMap(ActionTargetKind.init(rawValue:))
                .flatMap { kind in params["target_id"]?.stringValue.map { ActionTargetRef(kind: kind, id: $0) } }
            var arguments: [String: ActionValue] = [:]
            if case .object(let members)? = params["arguments"] {
                for (name, value) in members {
                    switch value {
                    case .string(let text): arguments[name] = .string(text)
                    case .bool(let flag): arguments[name] = .bool(flag)
                    case .number(let number): arguments[name] = number.rounded() == number ? ActionValue.int(Int(number)) : ActionValue.string(String(number))
                    default: continue
                    }
                }
            }
            var invocation = ActionInvocation(target: target, arguments: arguments, origin: .user)
            // A person's run as far as the action goes, but carried by the socket: a screenshot stays masked.
            invocation.viaControlSocket = true
            result["performed"] = .bool(services.registry.perform(ActionID(rawValue: id), invocation: invocation))
        }
        let windowID = params["window"]?.stringValue
        let window = windowID.flatMap { id in services.windows.controllers.first { $0.state.id == id }?.window }
            ?? services.windows.active?.window
        if params["undo"]?.boolValue == true {
            // As Cmd-Z: the newest undo toast, else the window's undo stack (moves and pins have no toast).
            result["undone"] = .bool(window.map { window in
                if CmuxToastCenter.shared.runUndo(in: window) { return true }
                guard let manager = window.undoManager, manager.canUndo else { return false }
                manager.undo()
                return true
            } ?? false)
        }
        if let variant = params["classic_toast"]?.stringValue, let toast = CmuxToast.classicImportGallery[variant], let window {
            _ = CmuxToastCenter.shared.show(toast, in: window)  // `action` is the landed look.
        }
        // `{show: {id, message, tone?, seconds?}}`: a toast as an app's `cmux.toast` shows one; `tone: "working"` spins
        // until the same id shows its result (captures of toasts v2's Running tests… → Tests passed).
        if case .object(let f)? = params["show"], let id = f["id"]?.stringValue, let text = f["message"]?.stringValue, let window {
            let tone = f["tone"]?.stringValue.flatMap(CmuxToastTone.init(rawValue:))
            let duration = tone == .working ? CmuxToast.untilClosed : .seconds(max(1, f["seconds"]?.doubleValue ?? 6))
            _ = CmuxToastCenter.shared.show(CmuxToast(id: id, message: text, duration: duration, tone: tone, cause: .person), in: window)
        }
        if let answer = params["stop_all"] { result["stop_all"] = showStopAll(answer, in: window) }
        if let id = params["press"]?.stringValue { result["pressed"] = .bool(window.map { CmuxToastCenter.shared.runAction(id: id, in: $0) } ?? false) }
        if let id = params["close"]?.stringValue { result["closed"] = .bool(window.map { CmuxToastCenter.shared.close(id: id, in: $0) } ?? false) }
        var windows: [JSONValue] = []
        for controller in services.windows.controllers {
            let toasts = controller.window.map { CmuxToastCenter.shared.toasts(in: $0) } ?? []
            windows.append(.object((controller.window.map(CmuxToastAvoidance.placementReport(in:)) ?? [:]).mapValues { JSONValue.array($0.map(JSONValue.string)) }.merging(["window": .string(controller.state.id), "toasts": .array(toasts.map(report))]) { $1 })) // + where they rest, what lifts them
        }
        result["windows"] = .array(windows)
        result["notices"] = .array(CmuxToastCenter.shared.notices.map { .string($0.jsonLine) }) // each toast asked for, shown or not
        // Every refusal HUD message so far, newest last.
        result["refusals"] = .array(services.refusalHUD.history.map(JSONValue.string))
        result["pane_not_ready"] = .array(services.daemon.paneNotReadyCauses.map(JSONValue.string)) // which request named a stand-in
        result["undo_steps"] = .number(Double(PinUndoStep.registered))
        return .object(result)
    }

    private static func report(_ toast: CmuxToast) -> JSONValue {
        .object(["id": .string(toast.id), "message": .string(toast.message), "action": toast.action.map { .string($0.title) } ?? .null, "secondary": toast.secondaryAction.map { .string($0.title) } ?? .null,
                 "close": toast.closeTitle.map(JSONValue.string) ?? .null, "detail": toast.detail.map(JSONValue.string) ?? .null, "undo": .bool(toast.action?.isUndo == true)])
    }

    private static func showStopAll(_ answer: JSONValue, in window: NSWindow?) -> JSONValue {
        guard let window else { return .object(["error": .string("no window")]) }
        // JSONSerialization raises (not throws) on a top level that is not an object.
        guard case .object = answer else { return .object(["error": .string("stop_all is not an object")]) }
        do {
            let data = try JSONSerialization.data(withJSONObject: answer.foundationObject)
            let toast = try CmuxToast.stopAll(decoding: data, duration: CmuxToast.untilClosed)
            CmuxToastCenter.shared.show(toast, in: window)
            return .bool(true)
        } catch {
            return .object(["error": .string("not a chief.stop {all} answer: \(error)")])
        }
    }
}
#endif
