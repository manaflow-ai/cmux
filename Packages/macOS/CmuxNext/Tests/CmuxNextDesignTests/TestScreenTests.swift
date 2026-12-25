import CmuxNextTestSupport
import Testing

/// Tests that need a screen are skipped without one, and run (and so fail) where the job expects one.
@Suite struct TestScreenTests {
    @Test func aScreenRunsThem() {
        #expect(TestScreen.testsRun(screens: 1, environment: [:]))
    }

    @Test func noScreenSkipsThem() {
        #expect(!TestScreen.testsRun(screens: 0, environment: [:]))
        #expect(!TestScreen.testsRun(screens: 0, environment: ["CMUX_TEST_REQUIRE_GUI": "0"]))
    }

    @Test(arguments: TestScreen.expectedKeys)
    func aJobThatExpectsAScreenRunsThemWithoutOne(key: String) {
        #expect(TestScreen.testsRun(screens: 0, environment: [key: "1"]))
    }
}
