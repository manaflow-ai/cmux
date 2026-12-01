import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Reply validity is native request data only. It confers no person gesture: renderer redemption
/// and a fresh current-generation check are separate requirements at the eventual send boundary.
struct AgentPaneQuestionReplyTests {
    static func prompt(harness: String = "claude", allowsOther: Any? = true, multi: Any? = false,
                       label: String = "Glass", preview: String = "<b>preview</b>") -> [String: Any] {
        let options: [[String: Any]] = [["id": "glass", "label": label,
                                        "preview": ["text": preview.trimmingCharacters(in: .whitespacesAndNewlines), "format": "html"]],
                                       ["id": "paper", "label": "Paper"]]
        var item: [String: Any] = ["id": "q", "prompt": "Choose?", "options": options]
        if let multi { item["multiSelect"] = multi }
        if let allowsOther { item["allowsOther"] = allowsOther }
        let question: [String: Any] = ["harness": harness, "items": [item]]
        let request: [String: Any] = [
            "options": [["optionId": "yes", "kind": "allow_once"], ["optionId": "no", "kind": "reject_once"]],
            "toolCall": ["toolCallId": "call", "_meta": ["acpmux": ["question": question], "claude": ["tool": "AskUserQuestion"]],
                         "rawInput": ["questions": [["question": "Choose?", "options": [["label": label, "preview": preview],
                                                                                     ["label": "Paper"]]]]]]]
        return ["request": request]
    }

    static func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

}
