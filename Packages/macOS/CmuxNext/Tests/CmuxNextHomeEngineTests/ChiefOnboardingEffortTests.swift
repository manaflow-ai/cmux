import CmuxNextHome
@testable import CmuxNextHomeEngine
import Testing

/// Meet Chief's effort row and the Chief Settings popover's Effort menu show only the levels the app names: a raw id
/// ("ultra") is left out (Lucas 2026-12-08: "remove ultra from here"), and a harness whose levels the app names none
/// of keeps them all.
@MainActor @Suite struct ChiefOnboardingEffortTests {
    @Test func aLevelWithNoNameIsLeftOut() {
        let levels = [(value: "low", title: "Low"), (value: "xhigh", title: "Extra High"), (value: "ultra", title: "ultra")]
        #expect(HomeChiefEngineTitles.named(levels).map(\.value) == ["low", "xhigh"])
    }

    @Test func noNamedLevelKeepsThemAll() {
        let levels = [(value: "turbo", title: "turbo")]
        #expect(HomeChiefEngineTitles.named(levels).map(\.value) == ["turbo"])
    }
}
