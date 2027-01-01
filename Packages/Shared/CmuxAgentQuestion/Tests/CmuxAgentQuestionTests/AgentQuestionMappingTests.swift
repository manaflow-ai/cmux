@testable import CmuxAgentQuestion
import Foundation
import Testing

/// The shared fixtures (Sources/CmuxAgentQuestion/Fixtures), which the webviews port replays too:
/// each acpmux permission record maps to its expected question.
@Suite struct AgentQuestionMappingTests {
    @Test func onlyCodexBackgroundAsksCarryTheAsyncMarker() throws {
        for (harness, delivery, expected) in [("codex", "async", true), ("codex", "sync", false), ("claude", "async", false)] {
            let normalized: AgentQuestionJSON = [
                "harness": .string(harness), "delivery": .string(delivery),
                "items": [["id": "q0", "prompt": "Season?", "options": []]],
            ]
            let request: AgentQuestionJSON = ["toolCall": ["_meta": ["acpmux": ["question": normalized]]]]
            let question = try #require(AgentQuestion(permissionRequest: request, permissionId: "p", session: "s"))
            let saved = try AgentQuestionJSON(data: JSONEncoder().encode(question))
            #expect(saved.at("source/async") == (expected ? .bool(true) : nil))
        }
    }

    @Test func asyncMarkerAloneDoesNotTurnAPermissionIntoAQuestion() {
        let request: AgentQuestionJSON = [
            "toolCall": ["_meta": ["codexAppServer": ["delivery": "async"]]],
            "options": [["optionId": "allow", "kind": "allow_once"]],
        ]
        #expect(AgentQuestion(permissionRequest: request, permissionId: "p", session: "s") == nil)
    }

    @Test func aRecordedSkipRemainsClosedAcrossVersions() throws {
        for reason in ["skipped", "unknown", ""] {
            let data = Data(#"{"kind":"cancelled","reason":"\#(reason)"}"#.utf8)
            let state = try JSONDecoder().decode(AgentQuestion.State.self, from: data)
            #expect(state != .pending)
            let wire = try AgentQuestionJSON(data: JSONEncoder().encode(state))
            #expect(wire["kind"] == "cancelled")
            #expect(wire["reason"] == (reason == "skipped" ? .string("skipped") : nil))
        }
    }

    @Test func everyFixtureMapsToItsExpectedQuestion() throws {
        let names = AgentQuestionFixture.names
        #expect(names.count >= 11)
        for name in names {
            let fixture = try AgentQuestionFixture(name: name)
            let mapped = try #require(fixture.mapped(), "\(name) did not map")
            #expect(mapped == fixture.question, "\(name)")
        }
    }

    #if canImport(Darwin)
    @Test func deflatedRequestFixtureLoadsIdenticallyToRaw() throws {
        let name = "pending-with-html-preview"
        let rawFixture = try AgentQuestionFixture(name: name)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-question-fixture-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcDir = AgentQuestionFixture.directory
        let reqRaw = try Data(contentsOf: srcDir.appendingPathComponent("\(name).request.json"))
        let reqDeflated = try (reqRaw as NSData).compressed(using: .zlib) as Data
        try reqDeflated.write(to: dir.appendingPathComponent("\(name).request.json.deflate"))
        let questionRaw = try Data(contentsOf: srcDir.appendingPathComponent("\(name).json"))
        try questionRaw.write(to: dir.appendingPathComponent("\(name).json"))

        let packedFixture = try AgentQuestionFixture(name: name, in: dir)
        #expect(packedFixture.request == rawFixture.request)
        #expect(packedFixture.question == rawFixture.question)
        #expect(packedFixture.mapped() == rawFixture.question)
    }

    @Test func archivedFixturesInChunksPackListAndLoadIdenticallyToRaw() throws {
        let srcDir = AgentQuestionFixture.directory
        let rawNames = AgentQuestionFixture.names
        #expect(rawNames.count >= 11)

        var items: [(name: Data, payload: Data)] = []
        for name in rawNames {
            for suffix in [".request.json", ".json"] {
                let fileName = name + suffix
                let raw = try Data(contentsOf: srcDir.appendingPathComponent(fileName))
                let deflated = try (raw as NSData).compressed(using: .zlib) as Data
                items.append((Data(fileName.utf8), deflated))
            }
        }
        items.sort { $0.name.lexicographicallyPrecedes($1.name) }

        var blob = Data("CMUXPK01".utf8)
        func appendLE(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { blob.append(contentsOf: $0) }
        }
        appendLE(UInt32(items.count))
        let tableEnd = 12 + items.count * 16
        let namesTotal = items.reduce(0) { $0 + $1.name.count }
        var nameCursor = tableEnd
        var dataCursor = tableEnd + namesTotal
        for item in items {
            appendLE(UInt32(nameCursor))
            appendLE(UInt32(item.name.count))
            appendLE(UInt32(dataCursor))
            appendLE(UInt32(item.payload.count))
            nameCursor += item.name.count
            dataCursor += item.payload.count
        }
        for item in items { blob.append(item.name) }
        for item in items { blob.append(item.payload) }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-question-archive-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try blob.write(to: dir.appendingPathComponent("chunks.pack"))

        #expect(AgentQuestionFixture.names(in: dir) == rawNames)
        for name in rawNames {
            let rawFixture = try AgentQuestionFixture(name: name)
            let archivedFixture = try AgentQuestionFixture(name: name, in: dir)
            #expect(archivedFixture.request == rawFixture.request, "\(name)")
            #expect(archivedFixture.question == rawFixture.question, "\(name)")
            #expect(archivedFixture.mapped() == rawFixture.question, "\(name)")
        }
    }
    #endif
}