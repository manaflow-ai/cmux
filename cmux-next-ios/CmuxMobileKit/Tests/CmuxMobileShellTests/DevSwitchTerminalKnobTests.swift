#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import Testing

/// `terminal.knob`: the catalog's entry and CmuxMobileTerminal's reader agree: the same key, every
/// look listed once with its label, and the catalog's default is what ships.
@Suite struct DevSwitchTerminalKnobTests {
    @Test func catalogMatchesJoystickLook() throws {
        let entry = try #require(DevSwitches.named("terminal.knob"))
        #expect(entry.key == JoystickLook.defaultsKey)
        #expect(Set(entry.options.map(\.value)) == Set(JoystickLook.allCases.map(\.rawValue)))
        #expect(entry.options.count == JoystickLook.allCases.count)
        #expect(entry.defaultValue == JoystickLook.shipped.rawValue)
        for look in JoystickLook.allCases { #expect(entry.label(of: look.rawValue) == look.title) }
    }
}
#endif
