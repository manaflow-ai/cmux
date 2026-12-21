#if os(iOS)
import CmuxMobileAgentChat
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "ondevice-linux-agent")

/// The agent chat for Linux on this iPhone: a small coding agent whose model runs in cmux Cloud
/// (``LinuxAgentModel``) and whose tools run here, in the guest's hidden shell (``LinuxMachine/run(_:timeout:)``).
/// It speaks to the chat in the same events a Mac's agent does (ACP updates): its commands are tool calls
/// the chat groups and opens like a Mac agent's, and its files are the person's terminal's files.
@MainActor
public final class LinuxAgentSource: AgentSessionSource {
    public let summary: AgentSessionSummary
    private let machine: LinuxMachine
    private let model: LinuxAgentModel
    private var preferred = LinuxAgentModel.Preferred()
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []
    /// Every event so far, replayed to a reader that opens the chat later.
    private var history: [AgentSessionEvent] = []
    /// The conversation as the model reads it (Messages API `messages`).
    private var messages: [JSONValueLite] = []
    private var running: Task<Void, Never>?
    private var queue: [(text: String, promptID: String)] = []
    private var turnCount = 0

    static let maxSteps = 16
    static let outputLimitForModel = 12_000

    public init(summary: AgentSessionSummary, machine: LinuxMachine = .shared, model: LinuxAgentModel) {
        self.summary = summary
        self.machine = machine
        self.model = model
    }

    isolated deinit {
        running?.cancel()
        for continuation in continuations { continuation.finish() }
    }

    public func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        for event in history { continuation.yield(event) }
        continuations.append(continuation)
        return stream
    }

    public func openEvents() -> (held: [AgentSessionEvent], later: AsyncStream<AgentSessionEvent>) {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuations.append(continuation)
        return (history, stream)
    }

    public func send(_ intent: AgentClientIntent) {
        switch intent {
        case .prompt(let text, _, _, let promptID, _):
            if running != nil {
                queue.append((text, promptID))
                emit(.queued(text: text, promptId: promptID, position: queue.count))
            } else {
                startTurn(text: text, promptID: promptID)
            }
        case .cancel:
            machine.interruptAgent()
            running?.cancel()
        case .retryFailedTurn:
            if running == nil, let last = lastPrompt { startTurn(text: last, promptID: UUID().uuidString) }
        default:
            emit(.clientError(String(localized: "Linux on this iPhone's agent can't do that yet.")))
        }
    }

    private var lastPrompt: String?

    // MARK: Turns

    private func startTurn(text: String, promptID: String) {
        turnCount += 1
        lastPrompt = text
        let turnID = "linux-turn-\(turnCount)"
        emit(.userMessage(text: text, promptId: promptID, turnId: turnID, attachments: [], at: Date()))
        emit(.turnStarted(turnId: turnID, at: Date()))
        messages.append(.object(["role": .string("user"), "content": .string(text)]))
        running = Task { [weak self] in
            guard let self else { return }
            let (status, error) = await self.runTurn(turnID)
            self.emit(.turnResult(turnId: turnID, status: status, errorText: error, at: Date()))
            self.running = nil
            if let next = self.queue.first {
                self.queue.removeFirst()
                self.emit(.dequeued(promptId: next.promptID))
                self.startTurn(text: next.text, promptID: next.promptID)
            }
        }
    }

    private func runTurn(_ turnID: String) async -> (AgentTurn.Status, String?) {
        machine.start()
        for step in 0..<Self.maxSteps {
            if Task.isCancelled { return (.cancelled, nil) }
            let reply: [String: Any]
            do {
                let (data, used) = try await model.send(requestBody(), preferred: preferred)
                preferred = used
                reply = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            } catch is CancellationError {
                return (.cancelled, nil)
            } catch let failure as LinuxAgentModel.Failure {
                // The prompt stays in the conversation: Retry sends it again.
                return (.failed, failure.message)
            } catch {
                return (.failed, error.localizedDescription)
            }
            let content = reply["content"] as? [[String: Any]] ?? []
            messages.append(.object(["role": .string("assistant"), "content": JSONValueLite.from(content)]))
            var results: [JSONValueLite] = []
            for (index, block) in content.enumerated() {
                switch block["type"] as? String {
                case "text":
                    if let text = block["text"] as? String, !text.isEmpty {
                        emit(.update(.agentMessageChunk(text: text, messageId: "\(turnID)-m\(step)-\(index)")))
                    }
                case "tool_use":
                    let id = (block["id"] as? String) ?? UUID().uuidString
                    // Stopped: every tool call still gets its result, or the next request is refused.
                    if Task.isCancelled {
                        results.append(.object(["type": .string("tool_result"), "tool_use_id": .string(id),
                                                "content": .string("stopped by the person"), "is_error": .bool(true)]))
                        continue
                    }
                    let input = JSONValueLite.from(block["input"])
                    let result = await runTool(name: block["name"] as? String ?? "", input: input, callID: "\(turnID)-\(id)")
                    results.append(.object([
                        "type": .string("tool_result"), "tool_use_id": .string(id),
                        "content": .string(result.text), "is_error": .bool(result.failed),
                    ]))
                default:
                    break
                }
            }
            if results.isEmpty { return (.completed, nil) }
            messages.append(.object(["role": .string("user"), "content": .array(results)]))
            if Task.isCancelled {
                return (.cancelled, nil)
            }
        }
        return (.failed, String(localized: "The agent stopped after \(Self.maxSteps) steps."))
    }

    private func requestBody() -> [String: JSONValueLite] {
        [
            "max_tokens": .number(2048),
            "system": .string(Self.systemPrompt),
            "tools": .array(Self.tools),
            "messages": .array(messages),
        ]
    }

    // MARK: Tools

    private func runTool(name: String, input: JSONValueLite, callID: String) async -> (text: String, failed: Bool) {
        switch name {
        case "run_command":
            let command = input["command"]?.stringValue ?? ""
            let seconds: Int64 = if case .number(let value)? = input["timeout_seconds"] { Int64(min(120, max(1, value))) } else { 30 }
            emit(.update(.toolCall(ACPToolCall(id: callID, title: command, kind: .execute, status: .inProgress,
                                               rawInput: .object(["command": .string(command)])))))
            let result = await machine.run(command, timeout: .seconds(seconds))
            let shown = Self.clean(result.output)
            let failed = result.status != 0
            var forModel = String(shown.suffix(Self.outputLimitForModel))
            if result.timedOut { forModel += "\n[stopped after \(seconds) s]" }
            forModel += "\n[exit status \(result.status)]"
            emit(.update(.toolCallUpdate(ACPToolCallUpdate(
                toolCallId: callID, status: failed ? .failed : .completed,
                content: [.content(.text(shown.isEmpty ? (failed ? "exit \(result.status)" : "") : shown))],
                rawOutput: .object(["exit_code": .number(Double(result.status))])
            ))))
            return (forModel, failed)
        case "write_file":
            let path = input["path"]?.stringValue ?? ""
            let text = input["content"]?.stringValue ?? ""
            emit(.update(.toolCall(ACPToolCall(id: callID, title: "Write \(path)", kind: .edit, status: .inProgress,
                                               locations: [.init(path: path)]))))
            let quoted = Self.shellQuote(path)
            let old = await machine.run("cat \(quoted) 2>/dev/null", timeout: .seconds(10))
            let encoded = Data(text.utf8).base64EncodedString()
            let write = await machine.run("mkdir -p \"$(dirname \(quoted))\" && echo \(encoded) | base64 -d > \(quoted)", timeout: .seconds(20))
            let failed = write.status != 0
            emit(.update(.toolCallUpdate(ACPToolCallUpdate(
                toolCallId: callID, status: failed ? .failed : .completed,
                content: failed ? [.content(.text(Self.clean(write.output)))]
                    : [.diff(path: path, oldText: old.status == 0 ? old.output : nil, newText: text)]
            ))))
            return (failed ? "write failed: \(Self.clean(write.output))" : "wrote \(text.utf8.count) bytes to \(path)", failed)
        default:
            return ("unknown tool \(name)", true)
        }
    }

    static let tools: [JSONValueLite] = [
        .object([
            "name": .string("run_command"),
            "description": .string("Run a shell command (busybox sh) in the Linux machine and return its output and exit status. Commands run non-interactively in your own shell, which keeps its current folder between calls."),
            "input_schema": .object([
                "type": .string("object"),
                "properties": .object([
                    "command": .object(["type": .string("string"), "description": .string("The command line to run.")]),
                    "timeout_seconds": .object(["type": .string("number"), "description": .string("Stop it after this many seconds (default 30, at most 120).")]),
                ]),
                "required": .array([.string("command")]),
            ]),
        ]),
        .object([
            "name": .string("write_file"),
            "description": .string("Create or replace a file with the given content (parent folders are made)."),
            "input_schema": .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "content": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("path"), .string("content")]),
            ]),
        ]),
    ]

    static let systemPrompt = """
    You are a coding agent in cmux, working in a small Linux machine that runs on the person's iPhone (an \
    x86 PC emulated in WebAssembly). It is Buildroot Linux 6.8 (i686) with busybox: sh, ls, cat, grep, sed, \
    awk, vi, find, tar, gzip, base64, wc, sort and the other busybox applets, plus lua. There is no network, \
    no package manager, no compiler, no python, git or node. Memory is about 100 MB and files live in RAM \
    (/root is the home folder; they are gone when the machine restarts). The person has a terminal open in \
    the same machine and sees the same files.

    Use run_command for commands and write_file for files. Commands must not wait for input (no vi or \
    interactive programs). Keep output short: pipe long output through head. Work in small steps, check \
    what you did, and finish with a short plain answer of what you did and what the person can run. If a \
    request needs something this machine lacks, say so plainly and offer what it can do instead.
    """

    // MARK: Helpers

    /// Output without terminal colours and carriage returns (busybox ls colours its names).
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .newlines)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func emit(_ event: AgentSessionEvent) {
        history.append(event)
        for continuation in continuations { continuation.yield(event) }
    }
}
#endif
