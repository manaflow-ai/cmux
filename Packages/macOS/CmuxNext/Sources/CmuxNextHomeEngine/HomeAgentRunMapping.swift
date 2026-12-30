import CmuxHomeCore
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

/// Decode only authenticated tell tools (with the prompt's `_meta.cmux.sender`) and the Chief producer's report-note namespace.
nonisolated enum HomeAgentRunMapping {
    static func run(_ run: ConversationRunSummary, conversation: String, steps: [ConversationRunRows.Step],
                    author: (String) -> ParticipantID) -> HomeAgentRun {
        var messages: [HomeAgentRun.Message] = []
        messages.reserveCapacity(steps.count)
        for step in steps {
            let date = Date(timeIntervalSince1970: (step.at ?? step.tool?.startedAt ?? run.startedAt ?? 0) / 1000)
            if appendSpawned(step, date: date, into: &messages) {
                continue
            }
            if step.kind == "tool", let tool = step.tool,
               (isTellTool(tool.name) || tool.input?.isTellEnvelope == true),
               let id = tool.input?.id, hasNonWhitespace(id),
               let message = tool.input?.message {
                var body = message
                let reason = tool.output.map(fastTrim) ?? ""
                // A successful tool invocation can refuse delivery (cancelled agent, deleted VM).
                let refused = reason == "outcome: refused" || reason.hasPrefix("outcome: refused.")
                if (step.status == "failed" || tool.status == "failed" || refused),
                   let failureLabel = StatusIndicatorState.error.shortLabel {
                    body += reason.isEmpty ? "\n[\(failureLabel)]" : "\n[\(failureLabel): \(reason)]"
                }
                // A tell to an agent still in the Chief's queue waits with it (optchat-chief: "outcome: queued.").
                let queued = reason == "outcome: queued" || reason.hasPrefix("outcome: queued.")
                messages.append(HomeAgentRun.Message(id: step.id, sequence: step.seq ?? 0, revision: step.rev ?? 0,
                                                     peer: id, outgoing: true, text: body, date: date,
                                                     sender: tool.input?.sender, queued: queued))
            } else if step.kind == "note", step.id.hasPrefix("report:"), let body = step.text,
                      body.hasPrefix("["), let end = body.range(of: "] ") {
                let peer = String(body.dropFirst().prefix(upTo: end.lowerBound))
                let text = String(body[end.upperBound...])
                messages.append(HomeAgentRun.Message(id: step.id, sequence: step.seq ?? 0, revision: step.rev ?? 0,
                                                     peer: peer, outgoing: false, text: text, date: date,
                                                     sender: nil, queued: false))
            }
        }
        return HomeAgentRun(conversation: ConversationID(conversation), id: run.id, author: author(run.author),
                            turn: run.turn.map { IdempotencyKey($0) }, answers: (run.answers ?? []).map { MessageID($0) },
                            threadRoot: run.threadRoot.map { MessageID($0) }, revision: run.rev ?? 0, messages: messages)
    }

    @inline(__always)
    private static func isTellTool(_ name: String) -> Bool {
        switch name {
        case "tell", "optchat.tell", "mcp__optchat__tell": true
        default: false
        }
    }

    @inline(__always)
    private static func isSpawnTool(_ name: String) -> Bool {
        switch name {
        case "spawn", "optchat.spawn", "mcp__optchat__spawn": true
        default: false
        }
    }

    /// A finished `spawn` step's agents, their tasks and whether each waits in the Chief's queue: its answer has one
    /// `- a<N>: …` line per task, in task order, whether it started, was queued (`- a<N>: queued (…)`) or failed
    /// (optchat-chief subagents.rs). Does nothing for any other step, a spawn with no answer yet, or an answer whose
    /// lines name a different count of agents than it had tasks (a wrong name is worse than none).
    private static func appendSpawned(_ step: ConversationRunRows.Step, date: Date,
                                      into messages: inout [HomeAgentRun.Message]) -> Bool {
        guard step.kind == "tool", let tool = step.tool, let tasks = tool.input?.tasks, !tasks.isEmpty,
              isSpawnTool(tool.name) || tool.input?.isSpawnEnvelope == true,
              var output = tool.output else { return false }
        let startCount = messages.count
        let seq = step.seq ?? 0
        let rev = step.rev ?? 0
        let sender = step.tool?.input?.sender
        let matchedCount: Int = output.withUTF8 { buf in
            let count = buf.count
            var lineStart = 0
            var parsed = 0
            while lineStart < count {
                var lineEnd = lineStart
                while lineEnd < count, buf[lineEnd] != 0x0A { lineEnd += 1 }
                if lineEnd - lineStart >= 5,
                   buf[lineStart] == 0x2D,      // '-'
                   buf[lineStart + 1] == 0x20,  // ' '
                   buf[lineStart + 2] == 0x61 { // 'a'
                    // Scan for ':' after "- a"
                    var colon = lineStart + 3
                    var allDigits = true
                    while colon < lineEnd, buf[colon] != 0x3A {
                        let b = buf[colon]
                        if b < 0x30 || b > 0x39 { allDigits = false }
                        colon += 1
                    }
                    if colon < lineEnd, colon > lineStart + 3, allDigits {
                        if parsed >= tasks.count { return -1 }
                        let idStart = lineStart + 2
                        let idLen = colon - idStart
                        let peer = String(unsafeUninitializedCapacity: idLen) { out in
                            for i in 0..<idLen { out[i] = buf[idStart + i] }
                            return idLen
                        }
                        var outcomeStart = colon + 1
                        while outcomeStart < lineEnd, buf[outcomeStart] == 0x20 { outcomeStart += 1 }
                        let outcomeLen = lineEnd - outcomeStart
                        let queued = outcomeLen >= 6
                            && buf[outcomeStart] == 0x71      // 'q'
                            && buf[outcomeStart + 1] == 0x75  // 'u'
                            && buf[outcomeStart + 2] == 0x65  // 'e'
                            && buf[outcomeStart + 3] == 0x75  // 'u'
                            && buf[outcomeStart + 4] == 0x65  // 'e'
                            && buf[outcomeStart + 5] == 0x64  // 'd'
                            && (outcomeLen == 6 || buf[outcomeStart + 6] == 0x20 || buf[outcomeStart + 6] == 0x28)
                        // A spawn is the Chief's first message to each agent it started: its task (with the `Title:` line
                        // the agent's pill and chat are named by; user 2026-11-04, msg 21664).
                        messages.append(HomeAgentRun.Message(id: "\(step.id):\(peer)", sequence: seq, revision: rev,
                                                             peer: peer, outgoing: true, text: tasks[parsed],
                                                             date: date, sender: sender, queued: queued))
                        parsed += 1
                    }
                }
                lineStart = lineEnd + 1
            }
            return parsed
        }
        if matchedCount == tasks.count { return true }
        if messages.count > startCount { messages.removeSubrange(startCount..<messages.count) }
        return false
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    private static func hasNonWhitespace(_ value: String) -> Bool {
        var copy = value
        let asciiResult: Bool? = copy.withUTF8 { buf in
            for i in 0..<buf.count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespace(b) { return true }
            }
            return false
        }
        return asciiResult ?? !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func fastTrim(_ value: String) -> String {
        var copy = value
        let fast: String? = copy.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return value }
            var start = 0
            while start < count, isASCIIWhitespace(buf[start]) { start += 1 }
            if start < count, buf[start] >= 0x80 { return nil }
            var end = count
            while end > start, isASCIIWhitespace(buf[end - 1]) { end -= 1 }
            if end > start, buf[end - 1] >= 0x80 { return nil }
            if start == 0 && end == count { return value }
            let len = end - start
            return String(unsafeUninitializedCapacity: len) { out in
                for i in 0..<len { out[i] = buf[start + i] }
                return len
            }
        }
        return fast ?? value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
