@testable import CmuxNextHostedChief
import CmuxHomeCore
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings
import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextHomeEngine

/// Exhaustive behavioral parity and Release `-O` microbenchmarks for Wave 34A
/// pure runtime hot-path optimizations in `CmuxNextHomeEngine`.
@Suite struct HomeEngineRuntimeHotPathParityBenchTests {
    // MARK: - Reference BEFORE Baselines (exact pre-Wave34A logic for parity & A/B timing)

    private enum Baseline {
        static func chiefRFC3339(_ text: String) -> Date? {
            if let date = try? Date.ISO8601FormatStyle().parse(text) {
                return date
            } else if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
                return date
            }
            return nil
        }

        nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()

        static func homeCoreDate(_ text: String?) -> Date? {
            guard let text else { return nil }
            return isoFormatter.date(from: text)
        }

        static func timeKey(_ time: String) -> String {
            let plain = time.hasSuffix("Z") ? String(time.dropLast()) : time
            let parts = plain.split(separator: ".", maxSplits: 1)
            let fraction = parts.count > 1 ? String(parts[1].prefix(3)) : ""
            return String(parts.first ?? "") + "." + fraction.padding(toLength: 3, withPad: "0", startingAt: 0)
        }

        static func ordered(_ lists: [[HomeInboxRequest.Row]]) -> [HomeInboxRequest.Row] {
            let all = lists.flatMap { $0 }
            guard lists.filter({ !$0.isEmpty }).count > 1 else { return all }
            let pinned = all.filter(\.pinned).sorted { ($0.pinPosition ?? .max, $0.id) < ($1.pinPosition ?? .max, $1.id) }
            let keyedRest = all.filter { !$0.pinned }.map { (key: timeKey($0.activityAt), row: $0) }
            let rest = keyedRest.sorted { $0.key != $1.key ? $0.key > $1.key : $0.row.id < $1.row.id }.map(\.row)
            return pinned + rest
        }

        static func mentionsRuns(in text: String, participants: [ConversationParticipant]) -> [ConversationTextRun] {
            let utf16 = Array(text.utf16)
            let names = participants.map { ($0, $0.displayName.lowercased()) }.filter { !$0.1.isEmpty }
                .sorted { $0.1.utf16.count > $1.1.utf16.count }
            guard let longest = names.first?.1.utf16.count else { return [] }
            let window = longest + 8
            var runs: [ConversationTextRun] = []
            var index = 0
            while index < utf16.count {
                defer { index += 1 }
                guard utf16[index] == UInt16(UInt8(ascii: "@")), index == 0 || isBoundary(utf16[index - 1]) else { continue }
                let upper = min(utf16.count, index + 1 + window)
                let rest = String(decoding: utf16[(index + 1)..<upper], as: UTF16.self).lowercased()
                let match = names.first { rest.hasPrefix($0.1) }
                guard let (participant, name) = match else { continue }
                let end = index + 1 + name.utf16.count
                guard end <= utf16.count, end == utf16.count || isBoundary(utf16[end]) else { continue }
                runs.append(ConversationTextRun(start: index, length: end - index, mention: participant.id))
                index = end - 1
            }
            return runs
        }

        private static func isBoundary(_ unit: UInt16) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return true }
            return !CharacterSet.alphanumerics.contains(scalar) && scalar != "_"
        }

        static func machineFrame(_ output: String) -> String? {
            for line in output.split(separator: "\n", omittingEmptySubsequences: true) where line.hasPrefix("frame:") {
                let value = line.dropFirst("frame:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            return nil
        }

        static func machinePointer(_ output: String) -> CGPoint? {
            let rest = output.split(separator: "\n").filter { !$0.hasPrefix("frame:") }.joined(separator: "\n")
            guard let start = rest.firstIndex(of: "{"), let data = String(rest[start...]).data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let x = (value["x"] as? NSNumber)?.doubleValue, let y = (value["y"] as? NSNumber)?.doubleValue else { return nil }
            return CGPoint(x: x, y: y)
        }

        @MainActor
        static func machineInputStep(_ input: HomeChiefComputerInput) -> String? {
            func json(_ value: [String: Any]) -> String {
                (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            }
            func quoted(_ text: String) -> String {
                "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }
            func onWindow(_ at: String, _ tool: String, _ arguments: [String: Any]) -> String {
                "cua_win \(quoted(at)) \(tool) \(quoted(json(arguments)))"
            }
            func machineKey(_ name: String) -> String {
                switch name {
                case "Prior": return "pageup"
                case "Next": return "pagedown"
                case "space": return "space"
                default:
                    if let character = HomeChiefComputerKeys.punctuation.first(where: { $0.value == name })?.key { return String(character) }
                    return name.lowercased()
                }
            }
            switch input {
            case let .click(x, y, button, count):
                let name = button == 3 ? "right" : button == 2 ? "middle" : "left"
                let one = "cua click \(quoted(json(["x": x, "y": y, "button": name])))"
                return Array(repeating: one, count: min(max(count, 1), 3)).joined(separator: " && ")
            case .move:
                return nil
            case let .drag(fromX, fromY, toX, toY):
                return onWindow("\(fromX) \(fromY)", "drag", ["from_x": fromX, "from_y": fromY, "to_x": toX, "to_y": toY])
            case let .scroll(x, y, direction, amount):
                return onWindow("\(x) \(y)", "scroll", ["x": x, "y": y, "direction": direction, "amount": max(amount, 1), "by": "line"])
            case let .type(text):
                return onWindow("", "type_text", ["text": text])
            case let .key(keys):
                let parts = keys.split(separator: "+").map { machineKey($0.trimmingCharacters(in: .whitespaces)) }
                return parts.count == 1 ? onWindow("", "press_key", ["key": parts[0]]) : onWindow("", "hotkey", ["keys": parts])
            }
        }

        static func parseBackends(_ answer: CmuxNextSettings.JSONValue, particleOpen: Bool) -> [HomeChiefBackendList.Backend] {
            let map = answer["harnesses"]?.objectValue ?? [:]
            let first = answer["defaultHarness"]?.stringValue
            let ids = map.keys.sorted { lhs, rhs in
                if lhs == first { return true }
                if rhs == first { return false }
                return lhs < rhs
            }
            return ids.compactMap { id in
                let entry = map[id] ?? .null
                let kind = entry["kind"]?.stringValue
                if HomeChiefBackendList.hidden.contains(id.lowercased()) || kind == "terminal" || kind == "cmux-router" || kind == "local-coderouter" { return nil }
                if entry["family"]?.stringValue == "chief" { return nil }
                if entry["pickable"]?.boolValue == false || entry["pickerHidden"]?.boolValue == true { return nil }
                if !particleOpen {
                    if entry["particle"]?.boolValue == true { return nil }
                    let named = { (v: String?) -> Bool in
                        guard let v = v?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
                        return v == "particle" || v.hasPrefix("particle-")
                    }
                    if named(id) || named(entry["family"]?.stringValue) { return nil }
                }
                let unavailable = entry["unavailable"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                let trimmed = entry["displayName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let name: String
                if let trimmed, !trimmed.isEmpty, trimmed.lowercased() != normalized {
                    name = trimmed
                } else {
                    name = HomeChiefBackendList.names[normalized] ?? id
                }
                return HomeChiefBackendList.Backend(id: id, name: name, unavailable: unavailable)
            }
        }
    }

    // MARK: - Parity Tests

    @Test func rfc3339DateParsingParity() {
        let samples = [
            "2026-11-06T16:02:11Z",
            "2026-11-06T16:02:11.0Z",
            "2026-11-06T16:02:11.5Z",
            "2026-11-06T16:02:11.12Z",
            "2026-11-06T16:02:11.123Z",
            "2026-11-06T16:02:11.123456Z",
            "2026-11-06T16:02:11.123456789Z",
            "2024-02-29T23:59:59.999Z",
            "2000-02-29T00:00:00Z",
            "1970-01-01T00:00:00Z",
            "1970-01-01T00:00:00.000Z",
            "2026-11-06T16:02:11+02:00",
            "2026-11-06T16:02:11.250-05:30",
            "2026-11-06T00:00:00-08:00",
            "2026-12-31T23:59:59+00:00",
            "2025-02-29T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-04-31T00:00:00Z",
            "2026-11-06T24:00:00Z",
            "2026-11-06T16:60:00Z",
            "2026-11-06T16:02:61Z",
            "2026-11-06T16:02:11.Z",
            "2026-11-06T16:02:11",
            "",
            "not-a-date",
        ]
        for s in samples {
            let actualChief = Date(chiefRFC3339: s)
            let expectedChief = Baseline.chiefRFC3339(s)
            if let a = actualChief, let e = expectedChief {
                #expect(abs(a.timeIntervalSince1970 - e.timeIntervalSince1970) < 1e-6, "chiefRFC3339 mismatch for \(s)")
            } else {
                #expect(actualChief == expectedChief, "chiefRFC3339 nil mismatch for \(s)")
            }

            let actualCore = HomeCoreMapping.date(s)
            let expectedCore = Baseline.homeCoreDate(s)
            if let a = actualCore, let e = expectedCore {
                #expect(abs(a.timeIntervalSince1970 - e.timeIntervalSince1970) < 1e-6, "HomeCoreMapping.date mismatch for \(s)")
            } else {
                #expect(actualCore == expectedCore, "HomeCoreMapping.date nil mismatch for \(s)")
            }
        }
    }

    @MainActor @Test func homeInboxMappingTimeKeyAndOrderedParity() throws {
        let timeSamples = [
            "2026-10-15T12:00:00Z",
            "2026-10-15T12:00:00.0Z",
            "2026-10-15T12:00:00.5Z",
            "2026-10-15T12:00:00.50Z",
            "2026-10-15T12:00:00.500Z",
            "2026-10-15T12:00:00.123456Z",
            "2026-10-15T12:00:00",
            "2026-10-15T12:00:00.99",
            "",
            "Z",
            ".5Z",
            "a..5Z",
            "2026",
            "2026-01",
            "café.1Z",
        ]
        for s in timeSamples {
            #expect(HomeInboxMapping.timeKey(s) == Baseline.timeKey(s), "timeKey mismatch for \(s)")
        }

        func makeRow(id: String, activityAt: String, pinned: Bool = false, pinPos: UInt64? = nil) throws -> HomeInboxRequest.Row {
            var dict: [String: Any] = [
                "id": id,
                "kind": "group",
                "name": "Row \(id)",
                "activity_at": activityAt,
                "unread": 0,
                "pinned": pinned,
                "marked_unread": false,
            ]
            if let pinPos { dict["pin_position"] = pinPos }
            let data = try JSONSerialization.data(withJSONObject: dict)
            return try JSONDecoder().decode(HomeInboxRequest.Row.self, from: data)
        }

        let list1 = try timeSamples.enumerated().map { idx, ts in
            try makeRow(id: "l1_\(idx)", activityAt: ts, pinned: idx % 5 == 0, pinPos: idx % 5 == 0 ? UInt64(idx) : nil)
        }
        let list2 = try timeSamples.reversed().enumerated().map { idx, ts in
            try makeRow(id: "l2_\(idx)", activityAt: ts, pinned: idx % 4 == 0, pinPos: idx % 4 == 0 ? UInt64(idx) : nil)
        }
        let actual = HomeInboxMapping.ordered([list1, list2])
        let expected = Baseline.ordered([list1, list2])
        #expect(actual.map(\.id) == expected.map(\.id))
        #expect(HomeInboxMapping.ordered([[], list1, []]).map(\.id) == list1.map(\.id))
        #expect(HomeInboxMapping.ordered([[], []]).isEmpty)
    }

    @Test func homeMentionsParity() {
        let asciiParticipants = [
            ConversationParticipant(id: "p1", kind: .human, displayName: "Al"),
            ConversationParticipant(id: "p2", kind: .human, displayName: "Alice"),
            ConversationParticipant(id: "p3", kind: .agent, displayName: "Chief"),
            ConversationParticipant(id: "p4", kind: .human, displayName: "Bob Smith"),
            ConversationParticipant(id: "p5", kind: .human, displayName: ""),
        ]
        let unicodeParticipants = asciiParticipants + [
            ConversationParticipant(id: "p6", kind: .human, displayName: "Élodie"),
            ConversationParticipant(id: "p7", kind: .human, displayName: "🦀Bot"),
        ]
        let texts = [
            "Hello world with no mentions at all.",
            "@Alice please ask @Al and @CHIEF!",
            "email@alice.com should not match, nor _@Al or @Alice_2",
            "@Bob Smith! (@al) @chief.",
            "Trailing @",
            "Multiple @@Alice @@@Chief",
            "Unicode: 🦀 @Élodie and @🦀Bot and @Alice!",
        ]
        for text in texts {
            #expect(HomeMentions.runs(in: text, participants: asciiParticipants) == Baseline.mentionsRuns(in: text, participants: asciiParticipants))
            #expect(HomeMentions.runs(in: text, participants: unicodeParticipants) == Baseline.mentionsRuns(in: text, participants: unicodeParticipants))
        }
    }

    @MainActor @Test func computerRouteFramePointerAndInputParity() {
        let bigBase64 = String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0NTY3ODkw", count: 4000)
        let outputs = [
            "frame:\(bigBase64)\n{\n  \"x\": 640,\n  \"y\": 480\n}\n",
            "noise line\nframe:  /9j/4AAQ  \n{\"x\": 12.5, \"y\": 99.25}\n",
            "frame:\n{\"x\": 1, \"y\": 2}\n",
            "frame:{abc\n",
            "no frame here\n{\"x\": 0, \"y\": 0}\n",
        ]
        for out in outputs {
            #expect(HomeChiefComputerRoute.machineFrame(out) == Baseline.machineFrame(out))
            #expect(HomeChiefComputerRoute.machinePointer(out) == Baseline.machinePointer(out))
        }

        #expect(HomeChiefComputerRoute.base(of: "agent_mux_123") == "v1/chiefs/agent_mux_123")
        #expect(HomeChiefComputerRoute.base(of: "agent_bad-dash") == nil)
        #expect(HomeChiefComputerRoute.localKey("conv_abc-123") == "local:conv_abc-123")
        #expect(HomeChiefComputerRoute.localKey("") == nil)
        #expect(HomeChiefComputerRoute.localKey("bad/slash") == nil)

        let inputs: [HomeChiefComputerInput] = [
            .click(x: 10, y: 20, button: 1, count: 1),
            .click(x: 10, y: 20, button: 2, count: 2),
            .click(x: 10, y: 20, button: 3, count: 5),
            .move(x: 1, y: 2),
            .drag(fromX: 1, fromY: 2, toX: 300, toY: 400),
            .scroll(x: 50, y: 60, direction: "down", amount: 0),
            .scroll(x: 50, y: 60, direction: "up", amount: 4),
            .type("hello 'world' / path \"quoted\" \\ line1\nline2\t\u{07} 🦀"),
            .key("Return"),
            .key("Prior"),
            .key("Next"),
            .key("space"),
            .key("ctrl+shift+question"),
            .key("ctrl+alt+apostrophe"),
            .key("ctrl+slash"),
        ]
        for input in inputs {
            let actual = HomeChiefComputerRoute.machineInputCommand(input)
            let expectedStep = Baseline.machineInputStep(input)
            if let expectedStep {
                #expect(actual?.hasSuffix(expectedStep) == true, "Mismatch for \(input)")
            } else {
                #expect(actual == nil)
            }
        }
    }

    private static func makeHarnessesJSON(entries: [String: CmuxNextSettings.JSONValue]) -> CmuxNextSettings.JSONValue {
        .object([
            "defaultHarness": .string("claude"),
            "harnesses": .object(entries),
        ])
    }

    @Test func backendListParity() {
        let harnesses = Self.makeHarnessesJSON(entries: [
            "claude": .object(["family": .string("claude")]),
            "codex": .object(["family": .string("codex"), "displayName": .string("Codex")]),
            "chief": .object(["family": .string("chief")]),
            "codex-acp": .object(["family": .string("codex")]),
            "particle": .object(["family": .string("particle"), "displayName": .string("Particle-1")]),
            "custom-a": .object(["family": .string("custom"), "displayName": .string("  Custom A  "), "unavailable": .string("missing")]),
            "terminal-x": .object(["family": .string("shell"), "kind": .string("terminal")]),
            "router-x": .object(["family": .string("router"), "kind": .string("cmux-router")]),
            "gemini": .object(["family": .string("gemini")]),
            "opencode": .object(["family": .string("opencode")]),
            "antigravity": .object(["family": .string("antigravity")]),
        ])
        for open in [false, true] {
            #expect(HomeChiefBackendList.parse(harnesses, particleOpen: open) == Baseline.parseBackends(harnesses, particleOpen: open))
        }
    }

    // MARK: - Release -O Microbenchmarks

    private static func measureMs(_ iterations: Int, _ body: () -> Void) -> Double {
        for _ in 0..<max(1, iterations / 20) { body() }
        let clock = ContinuousClock()
        let duration = clock.measure {
            for _ in 0..<iterations { body() }
        }
        let comps = duration.components
        return Double(comps.seconds) * 1000.0 + Double(comps.attoseconds) / 1e15
    }

    @MainActor @Test func releaseMicrobenchmarks() throws {
        var sink = 0

        // 1. Date(chiefRFC3339:) on fractional + whole timestamps
        let chiefDates = [
            "2026-11-06T16:02:11.123Z",
            "2026-11-06T16:02:11Z",
            "2026-11-06T16:02:11.987654Z",
            "2026-11-06T16:02:11.250-05:00",
        ]
        let b1 = Self.measureMs(1500) {
            for s in chiefDates { if Baseline.chiefRFC3339(s) != nil { sink &+= 1 } }
        }
        let a1 = Self.measureMs(1500) {
            for s in chiefDates { if Date(chiefRFC3339: s) != nil { sink &+= 1 } }
        }

        // 2. HomeCoreMapping.date(_:)
        let coreDates = [
            "2026-11-06T16:02:11.123Z",
            "2026-11-06T16:02:12.456Z",
            "2026-11-06T16:02:13.789Z",
            "2026-11-06T16:02:14.001Z",
        ]
        let b2 = Self.measureMs(2000) {
            for s in coreDates { if Baseline.homeCoreDate(s) != nil { sink &+= 1 } }
        }
        let a2 = Self.measureMs(2000) {
            for s in coreDates { if HomeCoreMapping.date(s) != nil { sink &+= 1 } }
        }

        // 3. HomeInboxMapping.ordered (2 owners x 150 rows)
        func makeRow(id: String, activityAt: String, pinned: Bool) throws -> HomeInboxRequest.Row {
            let dict: [String: Any] = [
                "id": id, "kind": "group", "name": "Room \(id)", "activity_at": activityAt,
                "unread": 0, "pinned": pinned, "marked_unread": false,
            ]
            return try JSONDecoder().decode(HomeInboxRequest.Row.self, from: JSONSerialization.data(withJSONObject: dict))
        }
        var ownerA: [HomeInboxRequest.Row] = []
        var ownerB: [HomeInboxRequest.Row] = []
        for i in 0..<150 {
            let dayA = 1 + (i % 28)
            let hourA = i % 24
            let minA = i % 60
            let secA = (i * 7) % 60
            let msA = (i * 13) % 1000
            let tsA = String(format: "2026-10-%02dT%02d:%02d:%02d.%03dZ", dayA, hourA, minA, secA, msA)
            ownerA.append(try makeRow(id: "a_\(i)", activityAt: tsA, pinned: i < 5))

            let hourB = (i + 3) % 24
            let secB = (i * 11) % 60
            let tsB = String(format: "2026-10-%02dT%02d:%02d:%02dZ", dayA, hourB, minA, secB)
            ownerB.append(try makeRow(id: "b_\(i)", activityAt: tsB, pinned: i < 3))
        }
        let b3 = Self.measureMs(150) { sink &+= Baseline.ordered([ownerA, ownerB]).count }
        let a3 = Self.measureMs(150) { sink &+= HomeInboxMapping.ordered([ownerA, ownerB]).count }

        // 4. HomeMentions.runs (messages with and without @)
        let participants = (0..<20).map { ConversationParticipant(id: "u\($0)", kind: .human, displayName: "Member \($0)") }
        let plainMsg = "This is a typical chat message discussing build performance and layout geometry with no mentions."
        let mentionMsg = "Hey @Member 12 and @Member 3, please check @Member 19 before merge!"
        let b4a = Self.measureMs(2000) { sink &+= Baseline.mentionsRuns(in: plainMsg, participants: participants).count }
        let a4a = Self.measureMs(2000) { sink &+= HomeMentions.runs(in: plainMsg, participants: participants).count }
        let b4b = Self.measureMs(2000) { sink &+= Baseline.mentionsRuns(in: mentionMsg, participants: participants).count }
        let a4b = Self.measureMs(2000) { sink &+= HomeMentions.runs(in: mentionMsg, participants: participants).count }

        // 5. HomeChiefComputerRoute.machineFrame + machinePointer on 1 MB capture output
        let frame1MB = "frame:" + String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0NTY3ODkw", count: 24_000) + "\n{\n  \"x\": 640,\n  \"y\": 480\n}\n"
        let b5 = Self.measureMs(25) {
            if let f = Baseline.machineFrame(frame1MB) { sink &+= f.utf8.count }
            if let p = Baseline.machinePointer(frame1MB) { sink &+= Int(p.x) }
        }
        let a5 = Self.measureMs(25) {
            if let f = HomeChiefComputerRoute.machineFrame(frame1MB) { sink &+= f.utf8.count }
            if let p = HomeChiefComputerRoute.machinePointer(frame1MB) { sink &+= Int(p.x) }
        }

        // 6. HomeChiefComputerRoute.machineInputCommand (apples-to-apples with prelude)
        let sampleInputs: [HomeChiefComputerInput] = [
            .click(x: 320, y: 240, button: 1, count: 2),
            .drag(fromX: 10, fromY: 20, toX: 500, toY: 600),
            .scroll(x: 400, y: 300, direction: "down", amount: 3),
            .type("git status && echo 'hello/world'"),
            .key("ctrl+shift+question"),
        ]
        let preludeSample = String(repeating: "x", count: 2800)
        let b6 = Self.measureMs(1500) {
            for inp in sampleInputs { if let s = Baseline.machineInputStep(inp) { sink &+= (preludeSample + s).utf8.count } }
        }
        let a6 = Self.measureMs(1500) {
            for inp in sampleInputs { if let s = HomeChiefComputerRoute.machineInputCommand(inp) { sink &+= s.utf8.count } }
        }

        // 7. HomeChiefBackendList.parse
        let harnesses = Self.makeHarnessesJSON(entries: [
            "claude": .object(["family": .string("claude")]),
            "codex": .object(["family": .string("codex"), "displayName": .string("Codex")]),
            "chief": .object(["family": .string("chief")]),
            "codex-acp": .object(["family": .string("codex")]),
            "codex-app-server": .object(["family": .string("codex")]),
            "opencode-v2": .object(["family": .string("opencode-v2")]),
            "particle": .object(["family": .string("particle"), "displayName": .string("Particle-1")]),
            "custom-a": .object(["family": .string("custom"), "displayName": .string("  Custom A  "), "unavailable": .string("missing")]),
            "terminal-x": .object(["family": .string("shell"), "kind": .string("terminal")]),
            "router-x": .object(["family": .string("router"), "kind": .string("cmux-router")]),
            "gemini": .object(["family": .string("gemini")]),
            "opencode": .object(["family": .string("opencode")]),
            "antigravity": .object(["family": .string("antigravity")]),
            "openrouter": .object(["family": .string("openrouter")]),
            "github-copilot": .object(["family": .string("github-copilot")]),
            "ollama": .object(["family": .string("ollama")]),
        ])
        let b7 = Self.measureMs(1500) { sink &+= Baseline.parseBackends(harnesses, particleOpen: false).count }
        let a7 = Self.measureMs(1500) { sink &+= HomeChiefBackendList.parse(harnesses, particleOpen: false).count }

        print(String(format: "WAVE34A_BENCH|Date(chiefRFC3339:)|%.3f|%.3f|%.2fx", b1, a1, b1 / max(a1, 1e-6)))
        print(String(format: "WAVE34A_BENCH|HomeCoreMapping.date|%.3f|%.3f|%.2fx", b2, a2, b2 / max(a2, 1e-6)))
        print(String(format: "WAVE34A_BENCH|HomeInboxMapping.ordered(300)|%.3f|%.3f|%.2fx", b3, a3, b3 / max(a3, 1e-6)))
        print(String(format: "WAVE34A_BENCH|HomeMentions.runs(no-@)|%.3f|%.3f|%.2fx", b4a, a4a, b4a / max(a4a, 1e-6)))
        print(String(format: "WAVE34A_BENCH|HomeMentions.runs(3-@)|%.3f|%.3f|%.2fx", b4b, a4b, b4b / max(a4b, 1e-6)))
        print(String(format: "WAVE34A_BENCH|ComputerRoute.frame+ptr(1MB)|%.3f|%.3f|%.2fx", b5, a5, b5 / max(a5, 1e-6)))
        print(String(format: "WAVE34A_BENCH|ComputerRoute.machineInput|%.3f|%.3f|%.2fx", b6, a6, b6 / max(a6, 1e-6)))
        print(String(format: "WAVE34A_BENCH|HomeChiefBackendList.parse|%.3f|%.3f|%.2fx", b7, a7, b7 / max(a7, 1e-6)))
        #expect(sink > 0)
    }
}
