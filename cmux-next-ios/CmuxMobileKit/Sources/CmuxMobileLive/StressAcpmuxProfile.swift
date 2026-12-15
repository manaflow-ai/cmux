// DEBUG and Demo builds only: the stress Mac's acpmux-heavy chat, for the chat perf bench.
#if DEBUG
import CmuxMobileAgentChat
import Foundation

/// `CMUX_MOBILE_STRESS_PROFILE=acpmux`: the stress Mac's history is not only recorded Codex turns
/// but what a long acpmux session holds on a real Mac (Aziz's phone, 2026-12-14): acpmux's
/// `[notice from acpmux] Background command finished …` prompts with tens of kilobytes of command
/// output (shell text full of `$VAR` and paths), another agent's long messages, giant answers and
/// giant tool output, between the ordinary turns. Every chat gets the same turns in the same
/// places (a fixed seed), so two builds are measured on the same chat.
///
/// The turns are made here as acpmux journals them: the notice is a `user_message` whose
/// `_meta.provenance` is acpmux's `notice` (sender `acpmux`), so it goes through the same records
/// code (`AcpmuxRecords`, `AgentIncoming.parse`) and the same card as a Mac's.
enum StressAcpmuxProfile {
    static var isOn: Bool { ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_PROFILE"] == "acpmux" }

    /// What the history's `index`th turn is in the profile (nil: a recorded Codex turn).
    enum Slot { case notice(bytes: Int), agentMessage(bytes: Int), giantAnswer, giantTool }

    static func slot(_ index: Int) -> Slot? {
        switch index % 13 {
        case 2: return .notice(bytes: [1_200, 6_000, 24_000, 90_000][(index / 13) % 4])
        case 6: return .agentMessage(bytes: [900, 4_000, 16_000][(index / 13) % 3])
        case 9: return (index / 13) % 2 == 0 ? .giantAnswer : .giantTool
        default: return nil
        }
    }

    /// The prompt record of a slot that is another's message (nil: the person's prompt `text`).
    static func prompt(_ slot: Slot, turnID: String, index: Int) -> JSONValue? {
        switch slot {
        case .notice(let bytes):
            let task = "bg-" + String(0xd41954c7ffa8 &+ UInt64(index), radix: 16)
            let text = "[notice from acpmux] Background command finished: Run the lte rows before against the head's rule "
                + "(n=4, interleaved) and cmux-wg's integration tests at the base tip (exit 0) Task \(task): "
                + "cd ~/Development/cmux-wt/wg-delay-rebase && F=cmux-tui/crates/cmux-wg/src/delay_window.rs && mkdir -p bench-variants &&... "
                + "Last 20 lines of its output:\n" + output(bytes, seed: index)
            // A notice that is not a `bg-done-` prompt (an older acpmux, or a notice without its task id):
            // acpmux's notice provenance, drawn as the sender's card.
            return .object([
                "turnId": .string(turnID), "text": .string(text), "promptId": .string("notice-\(turnID)"),
                "_meta": .object(["provenance": .object([
                    "kind": .string("notice"), "from": .string("acpmux"), "fromName": .string("acpmux"),
                    "notice": .object(["sender": .string("acpmux"), "severity": .string("info")]),
                ])]),
            ])
        case .agentMessage(let bytes):
            let text = "From lane-wg-delay: " + prose(bytes, seed: index)
            return .object([
                "turnId": .string(turnID), "text": .string(text), "promptId": .string("msg-\(turnID)"),
                "_meta": .object(["provenance": .object([
                    "kind": .string("agent_message"), "from": .string("acp:lane-wg-delay"), "fromName": .string("lane-wg-delay"),
                ])]),
            ])
        case .giantAnswer, .giantTool:
            return nil
        }
    }

    /// The person's words for a slot whose prompt is theirs.
    static func personPrompt(_ slot: Slot) -> String {
        switch slot {
        case .giantAnswer: "Write up the whole delay window design, with the code and the numbers."
        case .giantTool: "Run the full wg test suite and show me everything."
        default: "ok"
        }
    }

    /// The agent's records for the slot's turn (its answer, and the tool run for `giantTool`).
    static func records(_ slot: Slot, tag: String) -> [JSONValue] {
        switch slot {
        case .notice:
            return answer("Noted: the background run finished with exit 0. The `v2` rows are within noise of `before` "
                          + "(9.36 vs 9.34 s median), so the delay window change holds. I'll keep the head as is.", id: "\(tag)-ack")
        case .agentMessage:
            return answer("Thanks, lane-wg-delay. I read the whole report; picking up the rebase from here.", id: "\(tag)-ack")
        case .giantAnswer:
            var text = "## Delay window: the whole design\n\n" + prose(14_000, seed: 3) + "\n\n```rust\n"
            for line in 1...420 {
                text += "    let d\(line) = window.delay(\(line)).min(cap) + jitter(\(line)); // budget \(line * 3) us\n"
            }
            text += "```\n\n" + prose(9_000, seed: 5) + "\n"
            return answer(text, id: "\(tag)-giant")
        case .giantTool:
            let callID = "\(tag)-exec"
            let output = output(70_000, seed: 11)
            let start: JSONValue = .object([
                "dir": .string("in"), "kind": .string("tool_call"),
                "msg": update([
                    "kind": .string("execute"), "sessionUpdate": .string("tool_call"), "status": .string("in_progress"),
                    "title": .string("cargo test -p cmux-wg --release -- --nocapture"), "toolCallId": .string(callID),
                    "rawInput": .object(["command": .string("cargo test -p cmux-wg --release -- --nocapture"),
                                         "cwd": .string("/Users/me/Development/cmux-wt/wg-delay-rebase")]),
                ]),
            ])
            let end: JSONValue = .object([
                "dir": .string("in"), "kind": .string("tool_call_update"),
                "msg": update([
                    "sessionUpdate": .string("tool_call_update"), "status": .string("completed"), "toolCallId": .string(callID),
                    "content": .array([.object(["type": .string("content"), "content": .object(["type": .string("text"), "text": .string(output)])])]),
                    "rawOutput": .object(["exit_code": .number(0), "status": .string("completed"), "duration_ms": .number(93_400)]),
                ]),
            ])
            return [start, end] + answer("All 214 tests pass. The output is above.", id: "\(tag)-done")
        }
    }

    // MARK: Text

    private static func update(_ fields: [String: JSONValue]) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "method": .string("session/update"),
                 "params": .object(["sessionId": .string(""), "update": .object(fields)])])
    }

    private static func answer(_ text: String, id: String) -> [JSONValue] {
        // One chunk per ~4 KB, as a replayed journal carries a finished message.
        var records: [JSONValue] = []
        var chunk = ""
        func emit() {
            guard !chunk.isEmpty else { return }
            records.append(.object([
                "dir": .string("in"), "kind": .string("agent_message_chunk"),
                "msg": update(["content": .object(["text": .string(chunk), "type": .string("text")]),
                               "messageId": .string(id), "sessionUpdate": .string("agent_message_chunk")]),
            ]))
            chunk = ""
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            chunk += line
            chunk += "\n"
            if chunk.utf8.count > 4_000 { emit() }
        }
        if chunk.hasSuffix("\n") { chunk.removeLast() }
        emit()
        return records
    }

    /// Shell output of about `bytes`: bench rows, `$VAR` shell lines, paths and test lines (what
    /// tripped the inline math and the run-together text on the phone).
    static func output(_ bytes: Int, seed: Int) -> String {
        var out = ""
        var line = 0
        while out.utf8.count < bytes {
            let n = line + seed
            switch line % 6 {
            case 0: out += "('2', '\(n % 3)', 'v2') n 4 s [9.\(37 + n % 9), 9.39, 9.38, 9.38] med 9.38 p50 \(150 + n % 30) p95 175 max 177 ok True\n"
            case 1: out += "cmux-ci test: the command after -- is one argument with shell syntax: it runs as bash -o pipefail -c 'set -uo pipefail; W=$PWD; F=cmux-tui/crates/cmux-wg/src/delay_window.rs; S=$(mktemp -d); cp bench-variants/before.rs bench-variants/v2.rs $S/ || exit 5'\n"
            case 2: out += "test delay_window::tests::jitter_bounds_\(n) ... ok (\(n % 97) ms)\n"
            case 3: out += "   Compiling cmux-wg v0.\(n % 9).0 (/Users/me/Development/cmux-wt/wg-delay-rebase/cmux-tui/crates/cmux-wg)\n"
            case 4: out += "cmp -s $S/v2.rs $S/before.rs && exit 7; cd cmux-next-ios/rust; T=$HOME/.cache/wg-\(n); echo \"$T\" > /dev/null\n"
            default: out += "    Finished `release` profile [optimized] target(s) in \(n % 60).\(n % 10)s, \(n % 400) KB of output so far\n"
            }
            line += 1
        }
        return out
    }

    static func prose(_ bytes: Int, seed: Int) -> String {
        let words = ["the", "delay", "window", "keeps", "**each peer**", "under", "its", "*budget*", "while", "`delay_window.rs`",
                     "rebases", "onto", "the", "base", "tip;", "the", "lte", "rows", "hold", "within", "noise,", "and", "a",
                     "[report](https://example.com/wg)", "names", "every", "run."]
        var out = ""
        var index = seed
        var sentence = 0
        while out.utf8.count < bytes {
            out += words[index % words.count]
            sentence += 1
            if sentence % 90 == 0 { out += ".\n\n" } else { out += " " }
            index += 1
        }
        return out
    }
}
#endif
