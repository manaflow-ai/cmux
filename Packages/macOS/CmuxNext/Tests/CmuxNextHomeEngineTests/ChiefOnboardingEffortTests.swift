import CmuxNextHome
@testable import CmuxNextHomeEngine
import Testing

/// Meet Chief's effort row shows only the levels the app names: a raw id ("ultra") is left out (Lucas 2026-12-08:
/// "remove ultra from here"), and a harness whose levels the app names none of keeps them all.
@MainActor @Suite struct ChiefOnboardingEffortTests {
    typealias Item = HomeChiefOnboardingEngine.Item

    @Test func aLevelWithNoNameIsLeftOut() {
        let levels = [Item(value: "low", title: "Low"), Item(value: "xhigh", title: "Extra High"), Item(value: "ultra", title: "ultra")]
        #expect(HomeChiefOnboardingChief.named(levels).compactMap(\.value) == ["low", "xhigh"])
    }

    @Test func noNamedLevelKeepsThemAll() {
        let levels = [Item(value: "turbo", title: "turbo")]
        #expect(HomeChiefOnboardingChief.named(levels) == levels)
    }
}
