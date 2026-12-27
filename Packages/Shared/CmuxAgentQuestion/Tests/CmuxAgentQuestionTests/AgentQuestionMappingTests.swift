@testable import CmuxAgentQuestion
import Foundation
import Testing

/// The shared fixtures (Sources/CmuxAgentQuestion/Fixtures), which the webviews port replays too:
/// each acpmux permission record maps to its expected question.
@Suite struct AgentQuestionMappingTests {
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
    #endif
}