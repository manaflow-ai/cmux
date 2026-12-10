public import CmuxNextSettings
import Foundation

/// The native agent-pane debug request's positional arguments, passed unchanged to its web handler.
public struct AgentPaneDebugAutomationArguments {
    /// Native request verbs and their page handlers, kept beside the positional argument contract.
    /// `race_start` starts a race for the current chat from catalog targets `{harness, model?, effort?}`.
    /// `race_state` reads its record and stats, with an optional event-driven wait of up to 45 seconds.
    public static let functions: [String: String] = [
        "seed_rows": "seedRows", "fling": "startFling", "fling_stats": "flingStats",
        "perf_stats": "perfStats", "tick_watch": "tickWatch", "typing_stats": "typingStats", "reset_typing": "resetTyping",
        "open_menu": "openMenu", "acp_log": "acpLog", "acp_log_export": "acpLogExport",
        "chat_state": "chatState", "send_prompt": "sendPrompt", "new_chat": "newChat",
        "select_session": "selectSession", "answer_permission": "answerPermission", "open_changes": "openChanges",
        "set_model": "setModel", "models": "models", "stream": "stream", "pick_folder": "pickFolder",
        "compose_send": "composeSend", "run_mode": "runMode", "toast": "toast", "select_text": "selectText",
        "race_start": "raceStart", "race_state": "raceState",
        "load_seed": "loadSeed", "load_run": "loadRun", "layout_watch": "layoutWatch", "idle_probe": "idleProbe", "paste_probe": "pasteProbe",
    ]

    /// Actions that record the person's gesture before the native host forwards them to the page.
    public static let userVerbs: Set<String> = ["new_chat", "send_prompt", "select_session", "answer_permission", "pick_folder", "compose_send", "run_mode", "race_start"]

    private let action: String
    private let params: [String: JSONValue]

    /// The named page action and the native control request's named parameters.
    public init(action: String, parameters: [String: JSONValue]) {
        self.action = action
        params = parameters
    }

    /// Foundation values in the order the page handler accepts.
    public var values: [Any] {
        switch action {
        case "seed_rows":
            // `agents`: how many subagents the `subagents` fixture starts (2 when omitted).
            return [params["count"]?.intValue ?? 5000, params["fixture"]?.stringValue.map { $0 as Any } ?? NSNull(),
                    params["agents"]?.intValue.map { $0 as Any } ?? NSNull()]
        case "fling":
            var options: [String: Any] = ["wait": params["wait"]?.boolValue == true]
            if let nominal = params["nominal_ms"]?.doubleValue { options["nominal_ms"] = nominal }
            return [params["seconds"]?.doubleValue ?? 3, options]
        case "perf_stats":
            return [["raw": params["raw"]?.boolValue == true] as [String: Any]]
        case "tick_watch":
            var options: [String: Any] = ["stop": params["stop"]?.boolValue == true]
            if let nominal = params["nominal_ms"]?.doubleValue { options["nominal_ms"] = nominal }
            return [options]
        case "stream":
            // R104: a scripted reply streamed into `rows` synthetic rows (streamDebug.ts).
            var options: [String: Any] = [:]
            for key in ["rows", "seconds", "chunk_chars", "chunk_ms", "nominal_ms", "trace"] {
                if let value = params[key]?.doubleValue { options[key] = value }
            }
            return [options]
        case "load_seed":
            return [params["turns"]?.intValue ?? 5000]
        case "load_run", "layout_watch":
            // The chat under load (loadDebug.ts), or what moved after the page's first paint (layoutWatch.ts).
            var options: [String: Any] = [:]
            for key in ["seconds", "chunk_chars", "chunk_ms", "tool_every", "scroll_speed", "scroll_depth", "ms", "tolerance"] {
                if let value = params[key]?.doubleValue { options[key] = value }
            }
            return [options]
        case "paste_probe":
            // A screenshot pasted into the composer, timed until its chip shows (pasteProbe.ts).
            var options: [String: Any] = [:]
            for key in ["width", "height", "watchMs"] { if let value = params[key]?.intValue { options[key] = value } }
            if let kind = params["kind"]?.stringValue { options["kind"] = kind }
            for key in ["send", "read", "real", "edit"] { if let value = params[key]?.boolValue { options[key] = value } }
            return [options]
        case "idle_probe":
            // What the page asks for while nobody touches it (idleProbe.ts), over `ms`.
            return [params["ms"]?.doubleValue.map { ["ms": $0] as [String: Any] } ?? [:]]
        case "open_menu":
            return [params["label"]?.stringValue ?? ""]
        case "reset_typing":
            // `draft`: characters typed at the prompt's end first, so the measured keys go into a long prompt.
            return [params["draft"]?.intValue ?? 0]
        case "acp_log":
            return [params["limit"]?.intValue.map { ["limit": $0] as [String: Any] } ?? [:]]
        case "send_prompt", "compose_send", "toast":
            return [params["text"]?.stringValue ?? ""]
        case "select_text":
            // `selector`, and the characters `from` to `to` of its text (debug.ts selectText).
            return [params["selector"]?.stringValue ?? "", params["from"]?.intValue ?? 0, params["to"]?.intValue ?? 0]
        case "run_mode":
            return [params["mode"]?.stringValue ?? NSNull()]
        case "new_chat":
            return [params["harness"]?.stringValue ?? NSNull(), params["cwd"]?.stringValue ?? NSNull()]
        case "set_model":
            return [params["model"]?.stringValue ?? "", params["effort"]?.stringValue ?? NSNull()]
        case "select_session":
            return [params["session"]?.stringValue ?? ""]
        case "pick_folder":
            return [params["cwd"]?.stringValue ?? ""]
        case "answer_permission":
            var options: [String: Any] = [:]
            if let option = params["option"]?.stringValue { options["optionId"] = option }
            if let allow = params["allow"]?.boolValue { options["allow"] = allow }
            if let decision = params["decision"]?.stringValue { options["decision"] = decision }
            return [options]
        case "race_start":
            var input: [String: Any] = ["prompt": params["prompt"]?.stringValue ?? ""]
            input["candidates"] = (params["candidates"]?.arrayValue ?? []).map { value in
                (value.objectValue ?? [:]).reduce(into: [String: Any]()) { result, entry in
                    if let string = entry.value.stringValue { result[entry.key] = string }
                }
            }
            input["reviewer"] = (params["reviewer"]?.objectValue ?? [:]).reduce(into: [String: Any]()) { result, entry in
                if let string = entry.value.stringValue { result[entry.key] = string }
            }
            return [input]
        case "race_state":
            return [params["raceId"]?.stringValue ?? NSNull(), params["waitMs"]?.doubleValue ?? 0]
        default:
            return []
        }
    }
}
