import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import Testing

@MainActor @Suite struct JoinLineCountdownLabelCacheTests {
    @Test func cachesCountdownInkAcrossNonThresholdTicksAndInvalidatesOnUrgencyOrThemeChange() {
        let service = MachineJoinService(mint: { _ in .failure(.signedOut) }, list: { [] })
        let model = MachineJoinLineModel(service: service)
        let label = JoinLineCountdownLabel(model: model)
        var colorApplies = 0
        label.onApplyColor = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(label)

        // Crossing out of urgent (< 60) into normal (>= 60) updates textColor once.
        label.applyColor(secondsLeft: 180)
        #expect(colorApplies == 1)

        // Subsequent non-urgent ticks hit the resolved color cache.
        label.applyColor(secondsLeft: 179)
        label.applyColor(secondsLeft: 60)
        #expect(colorApplies == 1)

        // Dropping below 60 seconds switches to attention ink.
        label.applyColor(secondsLeft: 59)
        #expect(colorApplies == 2)

        label.applyColor(secondsLeft: 58)
        #expect(colorApplies == 2)

        // Light -> dark theme switch invalidates resolved colors.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        label.applyColor(secondsLeft: 58)
        #expect(colorApplies == 3)

        label.applyColor(secondsLeft: 57)
        #expect(colorApplies == 3)
    }
}
