import Foundation
#if canImport(QuartzCore)
import QuartzCore
#endif
import Testing
@testable import CmuxSpinner

/// Every spinner turns once per the shared period (Leo 2026-11-07: "Let's have all our spinners go
/// at that speed."), on the shared phase.
@Suite struct CmuxSpinnerTests {
    /// The token motion-scale.json holds, read from the source so a stale generated copy fails.
    private static func tokenSeconds() throws -> Double {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        let data = try Data(contentsOf: url.appendingPathComponent("schemas/motion-scale/motion-scale.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let spinner = try #require(json["spinner"] as? [String: Any])
        return try #require(spinner["ms"] as? Double) / 1000
    }

    @Test func periodIsTheSharedToken() throws {
        #expect(CmuxSpinnerPeriod().seconds == (try Self.tokenSeconds()))
        #expect(CmuxSpinnerPeriod().seconds == 2)
    }

    #if canImport(QuartzCore)
    @Test func oneTurnPerPeriodClockwise() {
        let spin = CmuxSpinnerLayer.turnAnimation(period: CmuxSpinnerPeriod())
        #expect(spin.keyPath == "transform.rotation.z")
        #expect(spin.duration == CmuxSpinnerPeriod().seconds)
        #expect(spin.repeatCount == .infinity)
        #if os(macOS)
        #expect((spin.toValue as? CGFloat) == -2 * .pi)
        #else
        #expect((spin.toValue as? CGFloat) == 2 * .pi)
        #endif
    }

    @Test func turningLayerUsesThePeriod() throws {
        let layer = CmuxSpinnerLayer()
        layer.spinnerStyle = .classic
        layer.animate(true)
        #expect(layer.isTurning)
        let spin = try #require(Self.animations(in: layer)[CmuxSpinnerLayer.turnKey])
        #expect(spin.duration == 2)
        layer.animate(false)
        #expect(!layer.isTurning)
    }

    /// Every style has a loop on the shared clock, keyed under the prefix (the feed's row-animation
    /// check skips them), and stops clean.
    @Test(arguments: CmuxSpinnerStyle.allCases)
    func everyStyleLoopsAndStops(style: CmuxSpinnerStyle) {
        let layer = CmuxSpinnerLayer()
        layer.spinnerStyle = style
        layer.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        layer.layoutIfNeeded()
        layer.animate(true)
        let running = Self.animations(in: layer)
        #expect(!running.isEmpty)
        #expect(running.keys.allSatisfy { $0.hasPrefix(CmuxSpinnerLayer.keyPrefix) })
        for animation in running.values {
            #expect(animation.repeatCount == .infinity)
            #expect(animation.duration > 0 && animation.duration <= CmuxSpinnerPeriod().seconds)
        }
        // The classic arc turns once per period; the spokes step; dots and chevron don't turn.
        #expect((running[CmuxSpinnerLayer.turnKey] != nil) == (style == .classic))
        layer.animate(false)
        #expect(!layer.isTurning)
    }

    /// Reduce Motion: nothing turns, travels or scales; a style fades its ink instead (the classic arc holds still).
    @Test(arguments: CmuxSpinnerStyle.allCases)
    func reduceMotionOnlyFades(style: CmuxSpinnerStyle) {
        let layer = CmuxSpinnerLayer()
        layer.spinnerStyle = style
        layer.reducesMotion = true
        layer.animate(true)
        let running = Self.animations(in: layer)
        if style == .classic {
            #expect(running.isEmpty)
        } else {
            #expect(Array(running.keys) == [CmuxSpinnerLayer.breatheKey])
            #expect((running[CmuxSpinnerLayer.breatheKey] as? CABasicAnimation)?.keyPath == "opacity")
        }
    }

    /// Changing the style while it moves keeps it moving, in the new style.
    @Test func styleChangeKeepsMoving() {
        let layer = CmuxSpinnerLayer()
        layer.spinnerStyle = .classic
        layer.animate(true)
        #expect(Self.animations(in: layer)[CmuxSpinnerLayer.turnKey] != nil)
        layer.spinnerStyle = .dots
        let running = Self.animations(in: layer)
        #expect(running["cmux.spinner.dots"] != nil)
        #expect(running[CmuxSpinnerLayer.turnKey] == nil)
    }

    /// The spokes step a spoke at a time, a turn a second, clockwise, as UIActivityIndicatorView and
    /// the list's refresh wheel do: discrete, never a smooth turn.
    @Test func spokesStepLikeTheSystemWheel() throws {
        let loop = CmuxSpinnerLayer.loop(style: .spokes, period: CmuxSpinnerPeriod())
        let step = try #require(loop.first?.2 as? CAKeyframeAnimation)
        #expect(loop.count == 1 && loop.first?.0 == .spin)
        #expect(step.keyPath == "transform.rotation.z")
        #expect(step.calculationMode == .discrete)
        #expect(step.duration == 1)
        let values = try #require(step.values as? [CGFloat])
        #expect(values.count == CmuxSpinnerLayer.spokeCount + 1)
        #if os(macOS)
        #expect(values.last == -2 * .pi)
        #else
        #expect(values.last == 2 * .pi)
        #endif
    }

    /// At rest the dots and spokes fall from full ink (a replicator clamps each instance's alpha to
    /// 0...1, so the ramp must start at 1 and go down, or every instance draws the same).
    @Test(arguments: [CmuxSpinnerStyle.dots, .spokes])
    func restRampFalls(style: CmuxSpinnerStyle) {
        let rest = CmuxSpinnerLayer.rest(style: style)
        #expect(rest.instanceOpacity == 1)
        #expect(rest.alphaOffset < 0)
        let count = style == .dots ? 3 : CmuxSpinnerLayer.spokeCount
        #expect(1 + Float(count - 1) * rest.alphaOffset > 0.1)
    }

    private static func animations(in layer: CALayer) -> [String: CAAnimation] {
        var found: [String: CAAnimation] = [:]
        for key in layer.animationKeys() ?? [] { found[key] = layer.animation(forKey: key) }
        for sub in layer.sublayers ?? [] { found.merge(animations(in: sub)) { a, _ in a } }
        return found
    }
    #endif

    @Test func phaseIsUnixTimeModPeriod() {
        let period = CmuxSpinnerPeriod()
        // 1000.5 s into Unix time is 0.5 s into a 2 s turn: the turn began 0.5 s ago.
        #expect(abs(period.turnBegan(mediaTime: 100, unixTime: 1000.5) - 99.5) < 1e-9)
        // Two spinners started at different moments share one phase.
        let early = period.turnBegan(mediaTime: 500, unixTime: 7000.25)
        let late = period.turnBegan(mediaTime: 500.37, unixTime: 7000.62)
        #expect(abs((early - late).truncatingRemainder(dividingBy: 2)) < 1e-9)
    }
}

@Suite struct CmuxSpinnerStyleTests {
    /// Each role's style on the phone (the usage rule), and the classic arc for every role on the Mac.
    /// On the phone: spokes everywhere but an agent at work, which draws dots (Aziz, 2026-12-04: the
    /// arc is "too heavy"; the button and connecting roles moved from it to spokes).
    @Test func eachRoleHasItsStyle() {
        #if os(macOS)
        #expect(CmuxSpinnerRole.allCases.allSatisfy { $0.standard == .classic })
        #else
        #expect(CmuxSpinnerRole.page.standard == .spokes)
        #expect(CmuxSpinnerRole.inline.standard == .spokes)
        #expect(CmuxSpinnerRole.button.standard == .spokes)
        #expect(CmuxSpinnerRole.thinking.standard == .dots)
        #expect(CmuxSpinnerRole.connecting.standard == .spokes)
        #expect(CmuxSpinnerRole.allCases.allSatisfy { [.spokes, .dots].contains($0.standard) })
        #endif
    }

    /// The arc is gone from the family: no style reads `arc`, and an `arc` an earlier DEV build
    /// stored in a switch draws the role's own style, never something else.
    @Test func arcIsGone() {
        #expect(CmuxSpinnerStyle(rawValue: "arc") == nil)
        #expect(!CmuxSpinnerStyle.allCases.map(\.rawValue).contains("arc"))
        #expect(!CmuxSpinnerStyle.allCases.map(\.title).contains("Arc"))
        for role in CmuxSpinnerRole.allCases {
            #expect(CmuxSpinnerStyle.resolve(role: role, everywhere: "arc", roleValue: nil) == role.standard)
            #expect(CmuxSpinnerStyle.resolve(role: role, everywhere: "auto", roleValue: "arc") == role.standard)
        }
    }

    /// `ui.spinner` naming a style wins for every role; `auto`, nothing or an unknown value leaves
    /// each role to its own switch, and an unknown role value to the role's standard.
    @Test func resolveOrder() {
        #expect(CmuxSpinnerStyle.resolve(role: .page, everywhere: "dots", roleValue: "classic") == .dots)
        #expect(CmuxSpinnerStyle.resolve(role: .page, everywhere: "auto", roleValue: "dots") == .dots)
        #expect(CmuxSpinnerStyle.resolve(role: .button, everywhere: nil, roleValue: "classic") == .classic)
        #expect(CmuxSpinnerStyle.resolve(role: .page, everywhere: nil, roleValue: "chevron") == .chevron)
        #expect(CmuxSpinnerStyle.resolve(role: .thinking, everywhere: "nope", roleValue: nil) == CmuxSpinnerRole.thinking.standard)
        #expect(CmuxSpinnerStyle.resolve(role: .button, everywhere: nil, roleValue: "nope") == CmuxSpinnerRole.button.standard)
    }

    @Test func readsTheSwitchKeys() throws {
        let defaults = try #require(UserDefaults(suiteName: "CmuxSpinnerStyleTests"))
        defaults.removePersistentDomain(forName: "CmuxSpinnerStyleTests")
        #expect(CmuxSpinnerStyle.current(for: .inline, in: defaults) == CmuxSpinnerRole.inline.standard)
        defaults.set("chevron", forKey: "devswitch.ui.spinner.inline")
        #expect(CmuxSpinnerStyle.current(for: .inline, in: defaults) == .chevron)
        #expect(CmuxSpinnerStyle.current(for: .page, in: defaults) == CmuxSpinnerRole.page.standard)
        defaults.set("dots", forKey: "devswitch.ui.spinner")
        #expect(CmuxSpinnerStyle.current(for: .inline, in: defaults) == .dots)
        #expect(CmuxSpinnerStyle.switchKey == "devswitch." + CmuxSpinnerStyle.switchName)
        #expect(CmuxSpinnerRole.connecting.switchKey == "devswitch.ui.spinner.connecting")
    }

    @Test func scaleSides() {
        #expect(CmuxSpinnerScale.allCases.map(\.side) == [14, 20, 28])
    }
}
