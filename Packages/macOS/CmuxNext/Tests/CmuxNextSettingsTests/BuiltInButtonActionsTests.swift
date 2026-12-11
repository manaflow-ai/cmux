import CmuxNextSettings
import Testing

@Suite struct BuiltInButtonActionsTests {
    @Test func simulatorButtonOpensTheInteractivePhonePane() {
        let expected = BuiltInButtonActions.Entry(
            configID: "cmux.newSimulator",
            actionID: "palette.newSimulatorPane",
            symbol: "iphone"
        )

        #expect(BuiltInButtonActions.entry(for: "cmux.newSimulator") == expected)
        #expect(BuiltInButtonActions.entry(for: "newSimulator") == expected)
        #expect(BuiltInButtonActions.entry(for: "new-simulator") == expected)
        #expect(BuiltInButtonActions.entry(for: "simulator") == expected)
        #expect(BuiltInButtonActions.unsupported.isDisjoint(with: [
            "cmux.newSimulator", "newSimulator", "new-simulator", "simulator",
        ]))
    }
}
