import CmuxNextSettings
import Testing

/// `app.closeAgentChat`: unset keeps a closed chat's session running (the default, no question);
/// `end` and `ask` read; any other value keeps and is reported.
struct CloseAgentChatSettingTests {
    private func parse(_ app: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["app": .object(app)]), validDensities: [], validMetrics: [])
    }

    @Test func unsetKeepsTheSessionRunning() {
        let snapshot = parse([:])
        #expect(snapshot.closeAgentChat == .keep)
        #expect(CmuxConfigSnapshot.closeAgentChatDefault == .keep)
        #expect(!snapshot.diagnostics.contains { $0.path == "app.closeAgentChat" })
    }

    @Test(arguments: [("keep", AgentChatCloseSession.keep), ("end", .end), ("ask", .ask)])
    func eachChoiceReads(_ raw: String, _ expected: AgentChatCloseSession) {
        let snapshot = parse(["closeAgentChat": .string(raw)])
        #expect(snapshot.closeAgentChat == expected)
        #expect(!snapshot.diagnostics.contains { $0.path == "app.closeAgentChat" })
    }

    @Test(arguments: [JSONValue.string("always"), .bool(true), .number(1)])
    func anotherValueKeepsAndIsReported(_ value: JSONValue) {
        let snapshot = parse(["closeAgentChat": value])
        #expect(snapshot.closeAgentChat == .keep)
        #expect(snapshot.diagnostics.contains { $0.path == "app.closeAgentChat" })
    }

    @Test func theSettingIsOneDescriptorInTheSchema() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: CmuxConfigSnapshot.closeAgentChatPath))
        #expect(descriptor.isPaletteExposed)
    }
}
