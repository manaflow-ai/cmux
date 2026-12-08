import CmuxNextDesign
import CmuxNextSettings
import Testing

/// Leo: "just leave it as an option. just dont make it the default."
struct StatusIndicatorStyleDefaultTests {
    @Test func thinArcIsTheDefaultAndPulsingDotRemainsSelectable() throws {
        let row = try #require(SettingsSchema.descriptor(for: ["appearance", "statusIndicator", "style"]))
        #expect(row.defaultValue == .string("arc"))
        guard case .choice(let choices) = row.kind else {
            Issue.record("Loading Indicator Style must offer choices")
            return
        }
        #expect(choices.map(\.value).contains("dot"))
        for value in [nil, "dot"] as [String?] {
            let indicator: JSONValue = .object(value.map { ["style": .string($0)] } ?? [:])
            let snapshot = CmuxConfigSnapshot.parse(
                .object(["appearance": .object(["statusIndicator": indicator])]),
                validDensities: [], validMetrics: [])
            #expect(snapshot.statusIndicator.style == (value == nil ? .arc : .dot))
            #expect(snapshot.diagnostics.isEmpty)
        }
    }

    @Test func everyOptionIsSelectableAndParses() throws {
        let row = try #require(SettingsSchema.descriptor(for: ["appearance", "statusIndicator", "style"]))
        guard case .choice(let choices) = row.kind else {
            Issue.record("Loading Indicator Style must offer choices")
            return
        }
        let choiceValues = Set(choices.map(\.value))
        for style in StatusIndicatorStyle.allCases {
            #expect(choiceValues.contains(style.rawValue), "Schema choices missing \(style.rawValue)")
            let indicator: JSONValue = .object(["style": .string(style.rawValue)])
            let snapshot = CmuxConfigSnapshot.parse(
                .object(["appearance": .object(["statusIndicator": indicator])]),
                validDensities: [], validMetrics: [])
            #expect(snapshot.statusIndicator.style == style)
            #expect(snapshot.diagnostics.isEmpty)
        }
    }

    @Test func everyOptionRendersInStatusIndicatorPlanForWorkingAndBusy() {
        for style in StatusIndicatorStyle.allCases {
            let workingPlan = StatusIndicatorPlan.make(.working, style: style, animates: true, set: .codex)
            let busyPlan = StatusIndicatorPlan.make(.busy, style: style, animates: true, set: .codex)
            switch style {
            case .arc:
                #expect(workingPlan.glyph == .arc && workingPlan.animation == .spin)
                #expect(busyPlan.glyph == .arc && busyPlan.animation == .spin)
            case .native:
                #expect(workingPlan.glyph == .native && workingPlan.animation == .step)
                #expect(busyPlan.glyph == .native && busyPlan.animation == .step)
            case .dot:
                #expect(workingPlan.glyph == .dot && workingPlan.animation == .pulse)
                #expect(busyPlan.glyph == .dot && busyPlan.animation == .pulse)
            case .braille:
                #expect(workingPlan.glyph == .braille && workingPlan.animation == .frames)
                #expect(busyPlan.glyph == .braille && busyPlan.animation == .frames)
            case .none:
                #expect(workingPlan.glyph == .none && workingPlan.animation == nil)
                #expect(busyPlan.glyph == .none && busyPlan.animation == nil)
            }
        }
    }

    @MainActor @Test func webThemeDeliversStatusIndicatorStyle() {
        let before = DesignSettings.shared.statusIndicator
        defer { DesignSettings.shared.statusIndicator = before }
        for style in StatusIndicatorStyle.allCases {
            var settings = StatusIndicatorSettings()
            settings.style = style
            DesignSettings.shared.statusIndicator = settings
            let theme = WebTheme(ThemeTokens.dark)
            #expect(theme.statusIndicatorStyle == style.rawValue)
            #expect(theme.payloadJSON.contains("\"statusIndicatorStyle\":\"\(style.rawValue)\""))
        }
    }
}
