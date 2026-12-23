#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import Testing

/// `terminal.jump`: the catalog's entry and CmuxMobileTerminal's reader agree.
@Suite struct DevSwitchTerminalJumpTests {
    @Test func catalogMatchesTerminalJumpStyle() throws {
        let entry = try #require(DevSwitches.named("terminal.jump"))
        #expect(entry.key == TerminalJumpStyle.defaultsKey)
        #expect(entry.options.map(\.value) == TerminalJumpStyle.allCases.map(\.rawValue))
        #expect(entry.defaultValue == TerminalJumpStyle.shipped.rawValue)
        for style in TerminalJumpStyle.allCases { #expect(entry.label(of: style.rawValue) == style.title) }
    }
}
#endif
