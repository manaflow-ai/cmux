import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The phone's transcript against the Mac's, over the fixtures both read (cmux-tui acpmux-book
/// `translate/fixtures`): `display-groups-cases.json` (the daemon's groups_tests.rs and the page's
/// displayGroupCases.test.ts read it too) and `transcript-words-cases.json` (the page's
/// transcriptWordsCases.test.ts). A rule or a word changed on one side fails here (cmux#68870:
/// the phone grouped every consecutive call under one line and read "Thought" for every thought).
@Suite struct TranscriptParityTests {
    static func fixture(_ name: String) throws -> [String: Any] {
        var root = URL(fileURLWithPath: #filePath)
        let path = "cmux-tui/crates/acpmux-book/src/translate/fixtures/\(name)"
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no \(path) above \(#filePath)")
            root = parent
        }
        let data = try Data(contentsOf: root.appendingPathComponent(path))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A fixture call (the page's tool shape) as the ACP call the phone decodes.
    static func call(_ id: String, _ tool: [String: Any]) -> ACPToolCall {
        let status = ACPToolCall.Status(rawValue: tool["status"] as? String ?? "") ?? .completed
        let kind: ACPToolCall.Kind = (tool["kind"] as? String).flatMap { ACPToolCall.Kind(rawValue: $0) } ?? .other
        var input: [String: JSONValue] = [:]
        if let summary = tool["inputSummary"] as? String, let data = summary.data(using: .utf8),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data), case .object(let object) = value {
            input = object
        }
        if let command = tool["command"] as? String { input["command"] = .string(command) }
        var content: [ACPToolCall.Content] = []
        if let output = tool["output"] as? String { content.append(.content(.text(output))) }
        for diff in tool["diffs"] as? [[String: Any]] ?? [] {
            content.append(.diff(path: diff["path"] as? String ?? "", oldText: diff["oldText"] as? String, newText: diff["newText"] as? String ?? ""))
        }
        let locations = (tool["locations"] as? [[String: Any]] ?? []).map { ACPToolCall.Location(path: $0["path"] as? String ?? "") }
        return ACPToolCall(id: id, title: tool["title"] as? String ?? "", kind: kind, status: status, content: content,
                           locations: locations, rawInput: input.isEmpty ? nil : .object(input))
    }

    @Test func displayGroupsMatchTheMacOnEverySharedCase() throws {
        let shared = try Self.fixture("display-groups-cases.json")
        let calls = try #require(shared["calls"] as? [String: [String: Any]])
        let cases = try #require(shared["cases"] as? [[String: Any]])
        #expect(cases.count > 20)
        var differ: [String] = []
        for entry in cases {
            let names = try #require(entry["entries"] as? [String])
            let ids = names.map { String($0.split(separator: ":")[0]) }
            let classes = try names.map { name -> ToolRunClass in
                let parts = name.split(separator: ":").map(String.init)
                if parts[1] == "thought" { return .thought }
                let tool = try #require(calls[parts[1]]?["tool"] as? [String: Any])
                return ToolRunClass.of(Self.call(parts[0], tool))
            }
            let groups = ToolRunGrouper.groups(classes).map { group -> [String] in
                let head: String = switch group {
                case .run(let kind, _): "run:\(kind.rawValue)"
                case .item: "item"
                case .mcp: "mcp"
                case .subsessions: "subsessionGroup"
                case .card: "card"
                case .sent: "sent"
                case .sentRun: "sentGroup"
                }
                return [head] + group.items.map { ids[$0] }
            }
            let want = try #require(entry["groups"] as? [[String]])
            if groups != want { differ.append("\(entry["name"] ?? ""): \(groups)") }
        }
        #expect(differ.isEmpty, "\(differ)")
    }

    @Test func eachSharedCallIsClassedAsTheMacClassesIt() throws {
        let shared = try Self.fixture("display-groups-cases.json")
        let calls = try #require(shared["calls"] as? [String: [String: Any]])
        for (name, entry) in calls {
            let tool = try #require(entry["tool"] as? [String: Any])
            let cls = ToolRunClass.of(Self.call(name, tool))
            let want = try #require(entry["class"] as? String)
            let got: String = switch cls {
            case .run(let kind, let diff): kind == .edits && diff ? "edits+diff" : kind.rawValue
            case .mcp(let key): "mcp:\(key)"
            case .subsessionStart: "subsession-start"
            case .sent: "sent"
            case .card: "card"
            case .plain: "plain"
            case .thought: "thought"
            }
            #expect(got == want, "\(name)")
        }
    }

    @Test func turnRowsGroupAsTheMacDoes() throws {
        // Three commands with a thought between: one run holding the thought in its place.
        let shared = try Self.fixture("display-groups-cases.json")
        let calls = try #require(shared["calls"] as? [String: [String: Any]])
        let command = try #require(calls["command"]?["tool"] as? [String: Any])
        let read = try #require(calls["read"]?["tool"] as? [String: Any])
        let items: [TurnItem] = [
            .thought(id: "t0", text: "Looking around"),
            .tool(Self.call("c1", command)), .thought(id: "t1", text: "Again"), .tool(Self.call("c2", command)),
            .tool(Self.call("r1", read)), .tool(Self.call("r2", read)),
        ]
        let rows = TurnRowBuilder.rows(items, hidden: [], permissionTools: []).rows
        #expect(rows.map(\.id) == ["c-c1", "c-r1", "c-r2"])
        guard case .toolGroup(let run) = rows[0] else { Issue.record("no run"); return }
        #expect(run.kind == .commands)
        #expect(run.entries.map(\.id) == ["t-t0", "c-c1", "t-t1", "c-c2"])
        #expect(ToolWording().runLabel(run) == "Ran 2 commands")
    }

    @Test func runLinesMatchTheMacWords() throws {
        let shared = try Self.fixture("transcript-words-cases.json")
        let calls = try #require(shared["calls"] as? [String: [String: Any]])
        for run in try #require(shared["runs"] as? [[String: Any]]) {
            let names = try #require(run["entries"] as? [String])
            let items = try names.enumerated().map { at, name in
                TurnItem.tool(Self.call("\(name)-\(at)", try #require(calls[name]?["tool"] as? [String: Any])))
            }
            let rows = TurnRowBuilder.rows(items, hidden: [], permissionTools: []).rows
            #expect(rows.count == 1, "\(run["name"] ?? "")")
            let label: String? = switch rows.first {
            case .toolGroup(let group)?: group.kind.rawValue == run["kind"] as? String ? ToolWording().runLabel(group) : "kind \(group.kind)"
            // One edit with its diff draws as its snippet, which names the file as the line does.
            case .edit(let call)?: ToolWording().runLabel(ToolRun(id: call.id, kind: .edits, entries: [.call(call)]))
            default: nil
            }
            #expect(label == run["label"] as? String, "\(run["name"] ?? "")")
        }
    }

    @Test func workedForMatchesTheMacWords() throws {
        let shared = try Self.fixture("transcript-words-cases.json")
        for worked in try #require(shared["worked"] as? [[String: Any]]) {
            let status = try #require(AgentTurn.Status(rawValue: worked["status"] as? String ?? ""))
            let ms = try #require(worked["ms"] as? Double)
            #expect(WorkedFold.label(status: status, seconds: ms / 1000) == worked["label"] as? String)
        }
    }

    @Test func thoughtLinesMatchTheMac() throws {
        let shared = try Self.fixture("transcript-words-cases.json")
        for thought in try #require(shared["thoughts"] as? [[String: Any]]) {
            #expect(ThoughtHead(thought["text"] as? String ?? "").line == thought["line"] as? String)
        }
    }

    @Test func callTimesMatchTheMac() throws {
        let shared = try Self.fixture("transcript-words-cases.json")
        for duration in try #require(shared["durations"] as? [[String: Any]]) {
            let ms = try #require(duration["ms"] as? Double)
            #expect(ToolWording().duration(ms / 1000) == duration["label"] as? String)
        }
    }
}
