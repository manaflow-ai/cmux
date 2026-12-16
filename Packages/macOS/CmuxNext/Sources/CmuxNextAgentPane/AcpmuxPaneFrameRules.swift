internal import CCmuxAgentPanePolicyFFI
import Foundation

/// The params rule (P0 strip, P1) and the answers rule of ``AcpmuxPaneMethods``, run by
/// cmux-agent-pane-policy (`params.rs`, `answers.rs`, the `frame_rules` op) on the frame the relay
/// parsed. Swift keeps only the call: the pane's state (mode fields, the pending question's keys)
/// goes in, the stripped frame and the rule broken come back.
nonisolated extension AcpmuxPaneMethods {
    /// The app can load an older policy library. Only advertise the route when that library
    /// keeps it on every operation that can start or retarget a hosted chat.
    static let relaysInferenceMode = supportsInferenceMode(check: AgentPaneTransport.checkOne)

    /// Run the loaded library's full frame check once, with no socket, credential or real session.
    /// A successful check alone is insufficient because an older relay can drop unknown keys.
    static func supportsInferenceMode(check: (String, AgentPaneTransport.Snapshot) -> AgentPaneTransport.Checked) -> Bool {
        let sessions = AcpmuxPaneSessions()
        sessions.add("probe")
        let state = AgentPaneTransport.Snapshot(isFirst: false, localAppToken: nil, socketPath: nil,
                                                modeFields: nil, sessions: sessions, options: AcpmuxPermissionOptions())
        return ["free", "free_zdr", "zdr"].allSatisfy { mode in
            let meta = ["acpmux": ["inferenceMode": mode]]
            let operations: [(String, [String: Any])] = [
                ("chat.inference.new", ["_meta": ["acpmux": ["harness": "cmux", "inferenceMode": mode]]]),
                ("session/set_model", ["sessionId": "probe", "modelId": "particle-1", "_meta": meta]),
                ("acp.session.fork", ["sessionId": "probe", "live": true, "harness": "cloud-v2", "_meta": meta]),
            ]
            return operations.allSatisfy { method, params in
                let start = method == "chat.inference.new"
                let expected = start ? "session/new" : method
                let frame: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
                guard let text = AcpmuxRequestIds.encode(frame),
                      case .frame(let facts, let box) = check(text, state), facts.method == expected,
                      !start || (facts.startsLocalSession && facts.needsPathCheck) else { return false }
                return box.withFrame { checked in
                    let params = checked["params"] as? [String: Any]
                    let meta = params?["_meta"] as? [String: Any]
                    let mux = meta?["acpmux"] as? [String: Any]
                    return checked["method"] as? String == expected && mux?["inferenceMode"] as? String == mode
                }
            }
        }
    }

    /// The answers rule's bounds, which the question reply parser stays inside. Swift holds no copy:
    /// they are policy.json `question_answers`, read once through cmux-agent-pane-policy's `policy`
    /// op. A policy it cannot read gives zero bounds, so every answer is refused, never passed unchecked.
    struct AnswerBounds: Sendable, Equatable {
        var items = 0
        var listStrings = 0
        var valueBytes = 0
        var annotationBytes = 0
    }

    static let answerBounds: AnswerBounds = {
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let body = Data("{}".utf8)
        let code = body.withUnsafeBytes { raw in
            cmux_agent_pane_policy_call(nil, "policy", raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        guard code == 0, let bytes = out.ptr, out.len > 0,
              let reply = (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any],
              let answers = reply["question_answers"] as? [String: Any],
              let items = answers["maximum_items"] as? Int, let listStrings = answers["maximum_list_strings"] as? Int,
              let valueBytes = answers["maximum_value_bytes"] as? Int,
              let annotationBytes = answers["maximum_annotation_bytes"] as? Int
        else { return AnswerBounds() }
        return AnswerBounds(items: items, listStrings: listStrings, valueBytes: valueBytes,
                            annotationBytes: annotationBytes)
    }()

    struct FrameRules {
        /// The frame as the strips left it; nil when they changed nothing.
        var object: [String: Any]?
        var initializeKeys: [String] = []
        var dropped: [String] = []
        var paramsViolation: String?
        var answersViolation: String?
    }

    enum FrameRuleStep: String {
        case initializeOptIns = "initialize_opt_ins"
        case unknownParams = "unknown_params"
        case params
        case answers
    }

    /// `steps` in order on `object`. A frame the rules cannot read (no JSON form, a policy error)
    /// breaks the params rule, so it is refused, never passed unchecked.
    static func frameRules(_ object: [String: Any], steps: [FrameRuleStep], modeFields: Set<String>?,
                           options: AcpmuxPermissionOptions? = nil) -> FrameRules {
        let failed = FrameRules(paramsViolation: "frame rules unavailable")
        var request: [String: Any] = ["frame": object, "steps": steps.map(\.rawValue)]
        if let modeFields { request["mode_fields"] = modeFields.sorted() }
        if let options, let params = object["params"] as? [String: Any],
           let permission = params["permissionId"] as? String,
           let keys = options.questionKeys(permissionId: permission) {
            request["question_keys"] = keys.sorted()
        }
        guard JSONSerialization.isValidJSONObject(request),
              let body = try? JSONSerialization.data(withJSONObject: request) else { return failed }
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let code = body.withUnsafeBytes { raw in
            cmux_agent_pane_policy_call(nil, "frame_rules", raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        guard code == 0, let bytes = out.ptr, out.len > 0,
              let reply = (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any]
        else { return failed }
        return FrameRules(object: reply["frame"] as? [String: Any],
                          initializeKeys: reply["initialize_keys"] as? [String] ?? [],
                          dropped: reply["dropped"] as? [String] ?? [],
                          paramsViolation: reply["params"] as? String,
                          answersViolation: reply["answers"] as? String)
    }

    /// P0: `object` without the keys its method's lists do not name, and those keys' paths, sorted;
    /// nil when it names none.
    static func strippingUnknownParams(_ object: [String: Any], modeFields: Set<String>?) -> (object: [String: Any], dropped: [String])? {
        let rules = frameRules(object, steps: [.unknownParams], modeFields: modeFields)
        return rules.object.map { ($0, rules.dropped) }
    }

    /// An `initialize` without the `_meta.acpmux` opt-ins this app does not know; nil when it has none.
    static func strippingInitializeOptIns(_ object: [String: Any], modeFields: Set<String>?)
        -> (object: [String: Any], keys: [String])? {
        let rules = frameRules(object, steps: [.initializeOptIns], modeFields: modeFields)
        return rules.object.map { ($0, rules.initializeKeys) }
    }

    static func breaksParamsRule(_ object: [String: Any]?, modeFields: Set<String>?) -> Bool {
        paramsRuleViolation(object, modeFields: modeFields) != nil
    }

    /// Which part of the params rule the frame breaks (a key, never a value); nil when it keeps it.
    static func paramsRuleViolation(_ object: [String: Any]?, modeFields: Set<String>?) -> String? {
        guard let object else { return nil }
        return frameRules(object, steps: [.params], modeFields: modeFields).paramsViolation
    }

    static func breaksAnswersRule(_ object: [String: Any]?, options: AcpmuxPermissionOptions) -> Bool {
        answersRuleViolation(object, options: options) != nil
    }

    /// Which part of the answers rule the frame breaks (never an answer); nil when it keeps it.
    static func answersRuleViolation(_ object: [String: Any]?, options: AcpmuxPermissionOptions) -> String? {
        guard let object else { return nil }
        let rules = frameRules(object, steps: [.answers], modeFields: nil, options: options)
        return rules.answersViolation ?? rules.paramsViolation
    }
}
