@testable import CmuxNextDesign
import CmuxNextDesignTokens
import Testing

/// Settings > Loading Indicator > Indicator style ("Animation shown when an agent or command is running")
/// changed nothing a person could see (the user: "none of these settings actually work for changing the
/// loading indicator"): every icon set drew agent work its own way whatever the style, and the pages were
/// never told the style. The style now draws agent work in every set as it draws a command loading, the
/// pages get it with the theme, and the default arc keeps every drawing exactly as it was.
@MainActor struct StatusIndicatorStyleWorkingTests {
    private static let workingStates: [StatusIndicatorState] = [.working, .busy]

    private static func expected(_ style: StatusIndicatorStyle) -> (StatusIndicatorPlan.Glyph, StatusIndicatorPlan.Animation?) {
        switch style {
        case .arc: (.arc, .spin)
        case .native: (.native, .step)
        case .dot: (.dot, .pulse)
        case .braille: (.braille, .frames)
        case .none: (.none, nil)
        }
    }

    @Test func theDefaultStyleIsTheArc() {
        #expect(StatusIndicatorSettings().style == .arc)
    }

    @Test func everyStyleDrawsAgentWorkAndLoadingInTheDefaultSet() {
        for style in StatusIndicatorStyle.allCases {
            for state in Self.workingStates {
                let plan = StatusIndicatorPlan.make(state, style: style, animates: true, set: .codex)
                let (glyph, animation) = Self.expected(style)
                #expect(plan.glyph == glyph && plan.animation == animation, "\(style) \(state)")
            }
        }
    }

    @Test func theDefaultSetsAgentWorkIsUnchangedUnderTheDefaultStyle() {
        // The Codex-like set's grey arc, as before the setting reached agent work.
        #expect(StatusIndicatorPlan.make(.working, style: .arc, animates: true, set: .codex)
            == StatusIndicatorPlan(glyph: .arc, animation: .spin, tint: .spinner))
        #expect(StatusIndicatorPlan.working(tint: .spinner) == StatusIndicatorPlan(glyph: .arc, animation: .spin, tint: .spinner))
    }

    @Test func theCurrentSetKeepsItsDotsUnderTheDefaultStyleAndFollowsAPickedOne() {
        #expect(StatusIndicatorPlan.make(.working, style: .arc, animates: true, set: .current)
            == StatusIndicatorPlan(glyph: .dots, animation: .wave, tint: .accent))
        for style in StatusIndicatorStyle.allCases where style != .arc {
            let plan = StatusIndicatorPlan.make(.working, style: style, animates: true, set: .current)
            let (glyph, animation) = Self.expected(style)
            #expect(plan.glyph == glyph && plan.animation == animation, "\(style)")
        }
    }

    @Test func everyStyleStandsStillWhenNothingMayMove() {
        for style in StatusIndicatorStyle.allCases {
            let still = StatusIndicatorPlan.make(.working, style: style, animates: false, set: .codex)
            #expect(still.animation == nil)
            // Only the arc becomes the Codex-like set's still ring; another style keeps its first frame.
            if style != .arc { #expect(still.glyph == Self.expected(style).0, "\(style)") }
        }
    }

    @Test func knownProgressKeepsItsRingInEveryStyle() {
        for style in StatusIndicatorStyle.allCases {
            let plan = StatusIndicatorPlan.make(.working(progress: 0.4), style: style, animates: true, set: .codex)
            #expect(plan.glyph == .ring(progress: 0.4))
        }
    }

    @Test func thePagesGetTheStyleWithTheTheme() {
        let before = DesignSettings.shared.statusIndicator
        defer { DesignSettings.shared.statusIndicator = before }
        for style in StatusIndicatorStyle.allCases {
            var settings = StatusIndicatorSettings()
            settings.style = style
            DesignSettings.shared.statusIndicator = settings
            let theme = WebTheme(.unresolved)
            #expect(theme.statusIndicatorStyle == style.rawValue)
            #expect(theme.payloadJSON.contains("\"statusIndicatorStyle\":\"\(style.rawValue)\""))
        }
    }

    @Test func theThemeScriptWritesTheStyleOnTheRoot() {
        let script = WebTheme.bootstrapScript
        #expect(script.contains("root.setAttribute('data-status-indicator-style', payload.statusIndicatorStyle)"))
    }
}
