import Testing
@testable import CmuxNextBrowser

/// The in-tree frame-path switches (`CEFSwitches.inTreeFrameSwitches`): draw-now from fork API 40, the page thread from
/// fork API 41, only with in-tree pages on, and a development switch of the same name replaces the default.
@Suite struct CEFInTreeFrameSwitchTests {
    private let bundle = "com.cmuxterm.app.debug.in-tree-pages"

    @Test(arguments: [
        (Int32(39), [String]()),
        (Int32(40), [CEFSwitches.inTreeDrawNow]),
        (Int32(41), [CEFSwitches.inTreeDrawNow, CEFSwitches.pageThread]),
        (Int32(43), [CEFSwitches.inTreeDrawNow, CEFSwitches.pageThread]),
    ])
    func inTreePagesPassEachSwitchTheEngineHas(forkAPIVersion: Int32, expected: [String]) {
        let switches = CEFSwitches.current(forkAPIVersion: forkAPIVersion, bundleIdentifier: bundle,
                                           environment: [:], inTreePages: true)
        #expect(switches.inTreeFrameSwitches == expected)
        #expect(switches.arguments.filter(Self.isInTreeFrameSwitch) == expected)
    }

    @Test(arguments: [Int32(0), 39, 40, 41, 43])
    func childWindowPagesPassNone(forkAPIVersion: Int32) {
        let switches = CEFSwitches.current(forkAPIVersion: forkAPIVersion, bundleIdentifier: bundle, environment: [:])
        #expect(!switches.inTreePages)
        #expect(switches.inTreeFrameSwitches.isEmpty)
        #expect(!switches.arguments.contains(where: Self.isInTreeFrameSwitch))
    }

    @Test func aDevelopmentSwitchReplacesTheDefault() {
        let switches = CEFSwitches(forkAPIVersion: 41, useMockKeychain: true, loadExtensions: [],
                                   extraSwitches: ["cmux-page-thread=send,follow", "cmux-in-tree-draw-now=off"],
                                   inTreePages: true)
        #expect(switches.inTreeFrameSwitches.isEmpty)
        #expect(switches.arguments.filter(Self.isInTreeFrameSwitch)
            == ["cmux-page-thread=send,follow", "cmux-in-tree-draw-now=off"])
    }

    @Test func aDevelopmentSwitchForOnePartKeepsTheOther() {
        let switches = CEFSwitches(forkAPIVersion: 41, useMockKeychain: true, loadExtensions: [],
                                   extraSwitches: ["cmux-page-thread=off"], inTreePages: true)
        #expect(switches.inTreeFrameSwitches == [CEFSwitches.inTreeDrawNow])
        #expect(switches.arguments.filter(Self.isInTreeFrameSwitch) == [CEFSwitches.inTreeDrawNow, "cmux-page-thread=off"])
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The development environment variable reaches the override (dashes dropped, colon separated).
    @Test func theEnvironmentOverrideReplacesTheDefault() {
        let switches = CEFSwitches.current(
            forkAPIVersion: 41, bundleIdentifier: bundle,
            environment: ["CMUX_NEXT_CEF_EXTRA_SWITCHES": "--cmux-page-thread=send:cmux-in-tree-draw-now=sync"],
            inTreePages: true)
        #expect(switches.inTreeFrameSwitches.isEmpty)
        #expect(switches.arguments.filter(Self.isInTreeFrameSwitch)
            == ["cmux-page-thread=send", "cmux-in-tree-draw-now=sync"])
    }
    #endif

    @Test func switchNameDropsTheValue() {
        #expect(CEFSwitches.switchName("cmux-page-thread=all") == "cmux-page-thread")
        #expect(CEFSwitches.switchName("cmux-page-thread") == "cmux-page-thread")
    }

    private static func isInTreeFrameSwitch(_ entry: String) -> Bool {
        ["cmux-page-thread", "cmux-in-tree-draw-now"].contains(String(CEFSwitches.switchName(entry)))
    }
}
