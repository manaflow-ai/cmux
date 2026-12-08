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
    /// FFI still carries the schema from before 2026-12-01.
    @Test func modifiedClicksDefaultToChromes() {
        let setting = links(nil).browserLinkClicks
        #expect(setting.cmdShiftClick.rawValue == "foregroundTab")
        #expect(setting.shiftClick.rawValue == "newWindow")
        #expect(setting.optionClick.rawValue == "download")
        #expect(setting.middleClick.rawValue == "backgroundTab")
    }

    @Test func linkPlacementIsAValidChoiceAndChromesDefaultStaysAvailable() {
        let snapshot = links(["shiftClick": .string("linkPlacement"), "cmdClick": .string("backgroundTab")])
        #expect(snapshot.browserLinkClicks.shiftClick.rawValue == "linkPlacement")
        #expect(snapshot.browserLinkClicks.cmdClick.rawValue == "backgroundTab")
        #expect(!snapshot.diagnostics.contains { $0.path.hasPrefix("browser.links") })
    }
}
