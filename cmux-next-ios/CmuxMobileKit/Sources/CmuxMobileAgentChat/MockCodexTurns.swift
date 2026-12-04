// DEBUG and Demo builds only: mock content is never compiled into Production.
#if DEBUG
import CmuxMobileModel
import Foundation

/// The events of one mock Codex turn, as acpmux's Codex bridge turns `codex app-server`
/// items into ACP (the Rust `cmux-mock-codex` plays the same shapes on a Mac): reasoning,
/// streamed answers, commands with output (one that fails), file edits as diffs, web searches,
/// a plan, an approval and a failed turn. Pure: ``MockCodexSession`` plays the steps.
enum MockCodexTurns {
    enum Step {
        case event(AgentSessionEvent)
        /// Milliseconds before the next step (a live turn only; history plays at once).
        case wait(Int)
        /// The turn stops on the person: `allow` or `deny` follows their answer.
        case approval(ACPPermissionRequest, allow: [AgentSessionEvent], deny: [AgentSessionEvent])
    }

    /// What one turn does. `mock:WORD` in the prompt forces a part, as with the Rust mock.
    struct Shape: Equatable {
        var reasoning = true
        var execs = 1
        var failingExec = false
        var edits = 1
        var web = false
        var plan = false
        var approval = false
        var error = false
        var longSections = 0

        static func pick(_ rng: inout StressRandom, prompt: String) -> Shape {
            let words = Set(prompt.split(whereSeparator: { $0 == " " || $0 == "(" || $0 == ")" }).map(String.init))
            if words.contains("mock:quick") {
                return Shape(reasoning: false, execs: 0, edits: 0, approval: words.contains("mock:approval"))
            }
            var shape = Shape(reasoning: rng.chance(85), execs: rng.below(3), failingExec: rng.chance(10), edits: rng.below(3),
                              web: rng.chance(20), plan: rng.chance(10), approval: rng.chance(10), error: rng.chance(4),
                              longSections: rng.chance(8) ? 4 : 0)
            let all = words.contains("mock:all")
            if all || words.contains("mock:approval") { shape.approval = true }
            if all || words.contains("mock:web") { shape.web = true }
            if all || words.contains("mock:plan") { shape.plan = true }
            if all || words.contains("mock:edit") { shape.edits = max(shape.edits, 1) }
            if all || words.contains("mock:exec") { shape.execs = max(shape.execs, 1) }
            if words.contains("mock:long") { shape.longSections = 6 }
            if words.contains("mock:error") { shape.error = true }
            return shape
        }
    }

    static let files = ["src/link/dialer.rs", "src/frame/decode.rs", "Sources/Sidebar/RowView.swift", "web/src/upload.ts",
                        "src/auth/refresh.rs", "Sources/Settings/SettingsSheet.swift"]
    static let runs: [(String, String)] = [
        ("cargo test -p link", "running 42 tests\n........................................\ntest result: ok. 42 passed; 0 failed"),
        ("rg -n \"retry\" src", "src/link/dialer.rs:88:    let retry = Backoff::new();\nsrc/upload.rs:12:// retry once"),
        ("git status --short", " M src/link/dialer.rs\n M src/frame/decode.rs\n?? notes.md"),
        ("swift test --filter Sidebar", "Test Suite 'SidebarTests' passed\n\tExecuted 18 tests, with 0 failures"),
        ("bun run lint", "Checked 214 files in 1.8s. No fixes applied."),
    ]
    static let failingRun = ("cargo clippy -- -D warnings", "error: this `if` has identical blocks\n  --> src/frame/decode.rs:41:9\nerror: could not compile `frame`")
    static let queries = ["tokio backoff jitter best practice", "UICollectionView diffable reorder animation", "websocket close code 1006 cause"]
    static let thoughts = ["Checking how the dialer retries today before changing it.",
                           "The failing assertion compares frame lengths; the decoder may read past the header.",
                           "Two call sites share this path, so the fix belongs in the helper."]
    static let failure = "Mock Codex: the model stream ended early (mock, no model was called)."

    /// The steps of turn `turnID` for `prompt`, and the turn's failure text (nil: it completes).
    static func steps(turnID: String, prompt: String, shape: Shape, rng: inout StressRandom) -> (steps: [Step], error: String?) {
        var out: [Step] = []
        func say(_ text: String, _ id: String) {
            for chunk in chunks(text) {
                out.append(.event(.update(.agentMessageChunk(text: chunk, messageId: id))))
                out.append(.wait(40))
            }
        }
        if shape.reasoning {
            for chunk in chunks(thoughts[rng.below(thoughts.count)]) {
                out.append(.event(.update(.agentThoughtChunk(text: chunk))))
                out.append(.wait(30))
            }
        }
        say("I'll look at the code first.\n", "\(turnID)-m0")
        if shape.web {
            let query = queries[rng.below(queries.count)]
            let call = ACPToolCall(id: "\(turnID)-web", title: "Searching the web: \(query)", kind: .fetch, status: .inProgress,
                                   rawInput: .object(["query": .string(query)]))
            out.append(.event(.update(.toolCall(call))))
            out.append(.wait(600))
            out.append(.event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: call.id, status: .completed)))))
        }
        for n in 0..<shape.edits {
            let path = files[rng.below(files.count)]
            let (old, new) = edit(path: path, seed: rng.below(1000))
            out.append(.event(.update(.toolCall(ACPToolCall(id: "\(turnID)-edit\(n)", title: "Edit \(path)", kind: .edit,
                                                            status: .inProgress, locations: [.init(path: path)])))))
            out.append(.wait(400))
            out.append(.event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: "\(turnID)-edit\(n)", status: .completed,
                                                                        content: [.diff(path: path, oldText: old, newText: new)])))))
        }
        for n in 0..<(shape.execs + (shape.failingExec ? 1 : 0)) {
            let fails = shape.failingExec && n == shape.execs
            let (command, output) = fails ? failingRun : runs[rng.below(runs.count)]
            out += exec(id: "\(turnID)-x\(n)", command: command, output: output, exit: fails ? 1 : 0)
        }
        if shape.plan {
            let plan = "## Plan\n1. Reproduce the failure in a test\n2. Move the retry into the shared helper\n3. Update both call sites\n4. Run the suite\n"
            say(plan, "\(turnID)-plan")
        }
        if shape.approval {
            let command = "git push origin mock/stress"
            let call = ACPToolCall(id: "\(turnID)-ask", title: command, kind: .execute, status: .pending,
                                   rawInput: .object(["command": .string(command)]))
            out.append(.event(.update(.toolCall(call))))
            let request = ACPPermissionRequest(id: "\(turnID)-perm", toolCall: call, options: [
                ACPPermissionOption(id: "accept", name: "Yes", kind: .allowOnce),
                ACPPermissionOption(id: "acceptForSession", name: "Yes, and don't ask again this session", kind: .allowAlways),
                ACPPermissionOption(id: "decline", name: "No, and tell Codex what to do differently", kind: .rejectOnce),
            ], cwd: "~/Development/mock")
            let allow: [AgentSessionEvent] = [.update(.toolCallUpdate(ACPToolCallUpdate(
                toolCallId: call.id, status: .completed, content: [.content(.text("To github.com:mock/stress.git\n * [new branch] mock/stress"))],
                rawOutput: .object(["exit_code": .number(0)]))))]
            let deny: [AgentSessionEvent] = [.update(.toolCallUpdate(ACPToolCallUpdate(
                toolCallId: call.id, status: .failed, content: [.content(.text("Declined by the person."))])))]
            out.append(.approval(request, allow: allow, deny: deny))
        }
        if shape.error { return (out, failure) }
        var answer = "Done. I changed \(shape.edits) file\(shape.edits == 1 ? "" : "s") and ran \(shape.execs) command\(shape.execs == 1 ? "" : "s").\n"
        for section in 0..<shape.longSections {
            answer += "\n## Part \(section + 1)\n" + String(repeating: "The mock explains this step in detail so the transcript grows long. ", count: 8) + "\n"
        }
        say(answer, "\(turnID)-m1")
        out.append(.event(.update(.usage(used: 20_000 + rng.below(150_000), size: 272_000))))
        return (out, nil)
    }

    static func exec(id: String, command: String, output: String, exit: Int) -> [Step] {
        [.event(.update(.toolCall(ACPToolCall(id: id, title: command, kind: .execute, status: .inProgress,
                                              rawInput: .object(["command": .string(command)]))))),
         .wait(500),
         .event(.update(.toolCallUpdate(ACPToolCallUpdate(toolCallId: id, status: exit == 0 ? .completed : .failed,
                                                          content: [.content(.text(output))],
                                                          rawOutput: .object(["exit_code": .number(Double(exit))])))))]
    }

    /// A file before and after a one-line change.
    static func edit(path: String, seed: Int) -> (String, String) {
        let lines = (0..<14).map { "    let value\($0) = compute(\($0 + seed))" }
        var after = lines
        after[6] = "    let value6 = compute(\(6 + seed)).retrying(times: 3)"
        after.insert("    // retry: the link drops on Wi-Fi handoff", at: 6)
        let wrap = { (body: [String]) in "fn run() {\n" + body.joined(separator: "\n") + "\n}\n" }
        return (wrap(lines), wrap(after))
    }

    /// `text` in streamed pieces of about four words.
    static func chunks(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var words = 0
        for character in text {
            current.append(character)
            if character == " " { words += 1 }
            if words == 4 || character == "\n" {
                out.append(current)
                current = ""
                words = 0
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}
#endif
