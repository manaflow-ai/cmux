@testable import CmuxMobileAgentChat
import Foundation
import Testing
@testable import CmuxMobileLive

/// The iPhone chat shows what the Mac's agent pane shows for the same transcript (Aziz, 2026-12-03:
/// "don't show something that wouldn't be shown in the mac chat"; what is shown "must be in full
/// parity with mac").
///
/// Each fixture is a transcript of acpmux records (`webviews/test/fixtures/chat-display-plan/*.ndjson`)
/// with the Mac's display plan of it (`*.plan.json`, made by `webviews/scripts/chat-display-plan.ts`
/// from the pane's own code). The records go through the phone's decoder and store into its
/// transcript rows, closed (the chat as it opens) and with every "Worked for" open, and both are
/// read in the plan's terms: prompts, "Worked for" lines with their labels, replies, tool lines and
/// their labels, refused asks, footers.
@MainActor
@Suite struct ChatDisplayPlanParityTests {
    /// The simulated transcripts (`sim/scenarios.ts`): the phone must draw exactly the Mac's plan.
    nonisolated static let strict = [
        "sim-basic", "sim-codex-turn", "sim-failed-turn", "sim-long-turn-messages", "sim-parallel-tools",
        "sim-permission-wait", "sim-steer-mid-turn", "sim-stopped-turn", "sim-think-then-answer", "sim-thought-only-turn",
    ]

    final class Source: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "Chat", harness: "claude", agentName: "Claude",
                                          cwd: "~", workspaceTitle: "Project", macName: "Mac")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) {}
    }

    static var fixtures: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // CmuxMobileLiveTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // CmuxMobileKit
            .deletingLastPathComponent()  // cmux-next-ios
            .deletingLastPathComponent()  // repo
            .appending(path: "webviews/test/fixtures/chat-display-plan")
    }

    /// One line of a plan, in the terms both sides can say.
    struct Line: Equatable, CustomStringConvertible {
        var kind: String
        var text: String
        var description: String { "\(kind): \(text)" }
    }

    @Test(arguments: strict)
    func phoneDrawsTheMacPlan(_ name: String) throws {
        let plan = try Self.macPlan(name)
        let phone = try Self.phonePlan(name)
        #expect(phone.closed == plan.closed, "closed \(name)\nphone:\n\(phone.closed.map(\.description).joined(separator: "\n"))\nmac:\n\(plan.closed.map(\.description).joined(separator: "\n"))")
        #expect(phone.open == plan.open, "open \(name)\nphone:\n\(phone.open.map(\.description).joined(separator: "\n"))\nmac:\n\(plan.open.map(\.description).joined(separator: "\n"))")
    }

    /// A harness's to-do tool and Codex's sleep draw nothing, as on the Mac (hiddenTools.ts); a
    /// call merely titled like one still draws.
    @Test func housekeepingCallsDrawNothing() throws {
        let records = AcpmuxRecords(sessionID: "s")
        func call(_ id: String, _ extra: String) throws -> [AgentSessionEvent] {
            let line = #"{"seq":1,"at":1700000000000,"dir":"in","kind":"tool_call","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"\#(id)","title":"TodoWrite","kind":"other","status":"completed"\#(extra)}}}}"#
            return records.map(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)))
        }
        #expect(try call("a", #","_meta":{"claude":{"tool":"TodoWrite"}}"#).isEmpty)
        #expect(try call("b", #","_meta":{"acpmux":{"planTool":true}}"#).isEmpty)
        #expect(try call("c", #","name":"write_todos""#).isEmpty)
        #expect(try call("d", #","_meta":{"codexAppServer":{"itemType":"sleep"}}"#).isEmpty)
        #expect(try call("e", "").count == 1)
    }

    // MARK: The Mac's plan

    static func macPlan(_ name: String) throws -> (closed: [Line], open: [Line]) {
        let data = try Data(contentsOf: fixtures.appending(path: "\(name).plan.json"))
        let plan = try JSONDecoder().decode(JSONValue.self, from: data)
        func lines(_ rows: JSONValue?) -> [Line] {
            (rows?.arrayValue ?? []).flatMap { row -> [Line] in
                // Markdown's trailing whitespace draws nothing on either side.
                let text = (row["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                switch row["kind"]?.stringValue {
                case "prompt": return [Line(kind: "prompt", text: text)]
                case "reply": return [Line(kind: "reply", text: text)]
                case "worked":
                    let open = row["open"] == .bool(true)
                    return [Line(kind: open ? "worked-open" : "worked", text: row["label"]?.stringValue ?? "")]
                case "footer":
                    // An empty footer (turns.ts `isEmptyFooter`) takes no line: its controls show on
                    // hover only, which a phone has not. A footer with a label reads it ("Worked for
                    // 1s" under a turn with no fold); the phone's action row draws its time at its
                    // end, so only whether it draws counts.
                    if row["empty"] == .bool(true) { return [] }
                    return [Line(kind: "footer", text: "")]
                case "permissionRecord": return [Line(kind: "refused", text: "")]
                case "tools":
                    return (row["stretches"]?.arrayValue ?? []).flatMap { stretch -> [Line] in
                        if stretch["fold"] == .bool(true) { return [Line(kind: "tools", text: stretch["label"]?.stringValue ?? "")] }
                        return (stretch["groups"]?.arrayValue ?? []).map { group in
                            // A lone call reads its own line (I52's wording); the phone's line says
                            // what it ran the same way, so only the grouping and group labels compare.
                            let isItem = group["type"]?.stringValue == "item"
                            return Line(kind: isItem ? "tool" : "tools", text: isItem ? "" : group["label"]?.stringValue ?? "")
                        }
                    }
                default: return []  // date lines, session start: chrome both sides draw their own way
                }
            }
        }
        return (lines(plan["closed"]), lines(plan["open"]))
    }

    // MARK: The phone's plan

    static func store(_ name: String) throws -> AgentChatStore {
        let text = try String(contentsOf: fixtures.appending(path: "\(name).ndjson"), encoding: .utf8)
        let records = AcpmuxRecords(sessionID: "s")
        let events = try text.split(separator: "\n").flatMap { line in
            records.map(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)))
        }
        let store = AgentChatStore(source: Source())
        store.apply(.batch(events))
        return store
    }

    static func phonePlan(_ name: String) throws -> (closed: [Line], open: [Line]) {
        let store = try store(name)
        func lines(_ open: Bool) -> [Line] {
            let builder = ChatTranscriptBuilder(diffs: ChatDiffCache())
            let built = builder.build(turns: store.turns, pendingPermission: nil, askOpen: false, permissionBarHidden: false,
                                      folds: { open && $0.hasPrefix("worked-") ? true : nil })
            var out: [Line] = []
            var reply: String?
            func endReply() {
                if let text = reply { out.append(Line(kind: "reply", text: text)) }
                reply = nil
            }
            for row in built.flatMap(\.rows) {
                if case .block(let messageID, _) = row.kind {
                    // An answer is one row per block: the plan names the whole reply once.
                    if reply == nil { reply = Self.messageText(store, messageID) }
                    continue
                }
                endReply()
                switch row.kind {
                case .prompt(let text, _, _, _): out.append(Line(kind: "prompt", text: text))
                case .steer(let message): out.append(Line(kind: "prompt", text: message.text))
                case .incoming(let incoming, _, _): out.append(Line(kind: "prompt", text: incoming.raw))
                case .worked(let line): out.append(Line(kind: line.open ? "worked-open" : "worked", text: line.label))
                case .tool, .edit: out.append(Line(kind: "tool", text: ""))
                case .toolGroup(let calls, _):
                    let groups = MacToolRun.groups(calls)
                    if MacToolRun.folds(groups) {
                        out.append(Line(kind: "tools", text: MacToolRun.summary(calls)))
                    } else {
                        for group in groups {
                            switch group {
                            case .item: out.append(Line(kind: "tool", text: ""))
                            case .group(let kind, let calls): out.append(Line(kind: "tools", text: MacToolRun.groupLabel(kind, calls)))
                            case .mcp(let calls): out.append(Line(kind: "tools", text: MacToolRun.summary(calls)))
                            }
                        }
                    }
                case .permission(let record, _) where record.resolution != nil: out.append(Line(kind: "refused", text: ""))
                case .actions: out.append(Line(kind: "footer", text: ""))
                case .failed: out.append(Line(kind: "failed", text: ""))
                default: break
                }
            }
            endReply()
            return out
        }
        return (lines(false), lines(true))
    }

    static func messageText(_ store: AgentChatStore, _ messageID: String) -> String {
        for turn in store.turns {
            for case .message(let id, let markdown) in turn.items where id == messageID {
                return markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }
}
