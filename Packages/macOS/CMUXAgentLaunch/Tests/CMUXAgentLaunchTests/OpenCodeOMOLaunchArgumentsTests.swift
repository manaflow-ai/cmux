import Testing
@testable import CMUXAgentLaunch

/// `cmux omo` on OpenCode 2 (https://github.com/manaflow-ai/cmux/issues/74559).
struct OpenCodeOMOLaunchArgumentsTests {
    @Test(arguments: [
        ("2.4.4", 2),
        ("2.4.4\n", 2),
        ("2.4.4-canary.1", 2),
        ("2.4.4\u{FFFD}", 2),
        ("opencode 1.14.20", 1),
        ("v2.0.27", 2),
        ("0.15.31", 0),
    ])
    func readsTheMajorVersion(output: String, major: Int) {
        #expect(OpenCodeOMOLaunchArguments.majorVersion(fromVersionOutput: output) == major)
    }

    @Test(arguments: ["", "local", "opencode", "error: not found", "-2.4.4", "+2.4.4"])
    func outputWithoutAVersionHasNoMajor(output: String) {
        #expect(OpenCodeOMOLaunchArguments.majorVersion(fromVersionOutput: output) == nil)
    }

    @Test func openCode2GetsNoPortFlag() {
        // `opencode --port 4096` exits with help on OpenCode 2.
        #expect(OpenCodeOMOLaunchArguments(
            userArguments: [], openCodePort: "4096", majorVersion: 2
        ).resolvedArguments == [])
        #expect(OpenCodeOMOLaunchArguments(
            userArguments: ["--continue"], openCodePort: "4096", majorVersion: 3
        ).resolvedArguments == ["--continue"])
    }

    @Test func openCode1StillStartsItsServerOnThePort() {
        #expect(OpenCodeOMOLaunchArguments(
            userArguments: ["--continue"], openCodePort: "4096", majorVersion: 1
        ).resolvedArguments == ["--continue", "--port", "4096"])
    }

    @Test func anUnknownVersionKeepsTheOpenCode1Launch() {
        #expect(OpenCodeOMOLaunchArguments(
            userArguments: [], openCodePort: "51234", majorVersion: nil
        ).resolvedArguments == ["--port", "51234"])
    }

    @Test(arguments: [["--port", "5000"], ["--port=5000"]])
    func aUsersOwnPortIsPassedThroughUntouched(userArguments: [String]) {
        for major in [1, 2, nil] as [Int?] {
            #expect(OpenCodeOMOLaunchArguments(
                userArguments: userArguments, openCodePort: "4096", majorVersion: major
            ).resolvedArguments == userArguments)
        }
    }
}
