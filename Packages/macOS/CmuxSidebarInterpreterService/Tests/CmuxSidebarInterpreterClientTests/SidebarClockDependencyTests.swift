import CmuxSwiftRender
import Foundation
import Testing
@testable import CmuxSidebarInterpreterClient

@Suite("Isolated sidebar clock dependencies")
struct SidebarClockDependencyTests {
    @Test func cachedProgramReturnsCurrentBranchDependencies() throws {
        let runner = RenderInterpreterRunner()
        let source = "VStack { if showClock { Text(clock.time) } else { Text(\"off\") } }"
        var state: [String: SwiftValue] = [
            "showClock": .bool(true), "clock": .object(["time": .string("12:34:56")]),
        ]
        let first = runner.run(InterpreterRequest(id: 1, source: source, state: state))
        #expect(first.node?.children.first?.text == "12:34:56")
        let decoded = try JSONDecoder().decode(InterpreterResponse.self, from: JSONEncoder().encode(first))
        #expect(decoded.id == 1)
        #expect(decoded.readDataKeys == ["clock", "showClock"])
        state["showClock"] = .bool(false)
        let second = runner.run(InterpreterRequest(id: 2, source: source, state: state))
        #expect(second.node?.children.first?.text == "off")
        #expect(second.readDataKeys == ["showClock"])
    }

    @Test func legacyWorkerMetadataIsUnknownRatherThanEmpty() throws {
        let legacy = try JSONDecoder().decode(InterpreterResponse.self, from: Data(#"{"id":3,"node":null}"#.utf8))
        #expect(legacy.readDataKeys == nil)
        #expect(SidebarRenderResult(node: legacy.node, readDataKeys: legacy.readDataKeys).readsClock)
        let knownStatic = InterpreterResponse(id: 4, node: nil, readDataKeys: [])
        let decoded = try JSONDecoder().decode(InterpreterResponse.self, from: JSONEncoder().encode(knownStatic))
        #expect(decoded.readDataKeys == [])
        #expect(!SidebarRenderResult(node: decoded.node, readDataKeys: decoded.readDataKeys).readsClock)
    }
}
