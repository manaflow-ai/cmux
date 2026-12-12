import CmuxNextSettings
import Testing

/// `browser.links`: every modified click defaults to Chrome's (user 2026-12-01: "we need to match
/// chrome's behavior"; Command-click defaulted to `linkPlacement` from 2026-10-20 to then).
/// `linkPlacement` (a tab in the pane right of the page, or a new split there, where a terminal's
/// or a chat's Command-click lands) stays a choice for every modified click.
struct BrowserCmdClickLinkPlacementSettingTests {
    private func links(_ members: [String: JSONValue]?) -> CmuxConfigSnapshot {
        let root: JSONValue = members.map { .object(["browser": .object(["links": .object($0)])]) } ?? .object([:])
        return CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    /// The parse is Rust's (`link_rules.clicks`, defaults from the schema the app FFI embeds); Command-click's
    /// default there is `link_clicks_default_to_chrome` (cmux-config) and Swift's generated default is
    /// CmdClickOpensRightTests.theAppsBrowserMappingKeepsChromesCommandClick, so this read holds while the pinned
    /// FFI still carries the schema from before 2026-12-01. Shift-click's default (`splitRight` since 2026-12-06) is
    /// `shift_click_defaults_to_the_split_on_the_right` (cmux-config) and ``shiftClickDefaultsToTheSplitOnTheRight()``.
    @Test func modifiedClicksDefaultToChromes() {
        let setting = links(nil).browserLinkClicks
        #expect(setting.cmdShiftClick.rawValue == "foregroundTab")
        #expect(setting.optionClick.rawValue == "download")
        #expect(setting.middleClick.rawValue == "backgroundTab")
    }

    /// Lawrence 2026-12-06: "hold shift click should just open in split to right". Shift-click's default is the split
    /// right of the page (`splitRight`). The read through Rust waits on the re-pinned FFI (the pinned one still says
    /// `newWindow` and refuses `splitRight`), so this checks the schema's generated default, which the app falls back to.
    @Test func shiftClickDefaultsToTheSplitOnTheRight() {
        #expect(BrowserLinkClickSetting.fallback.shiftClick.rawValue == "splitRight")
        #expect(BrowserLinkClickSetting.Action(rawValue: "splitRight") != nil, "splitRight is no browser.links choice")
    }

    @Test func linkPlacementIsAValidChoiceAndChromesDefaultStaysAvailable() {
        let snapshot = links(["shiftClick": .string("linkPlacement"), "cmdClick": .string("backgroundTab")])
        #expect(snapshot.browserLinkClicks.shiftClick.rawValue == "linkPlacement")
        #expect(snapshot.browserLinkClicks.cmdClick.rawValue == "backgroundTab")
        #expect(!snapshot.diagnostics.contains { $0.path.hasPrefix("browser.links") })
    }
}
