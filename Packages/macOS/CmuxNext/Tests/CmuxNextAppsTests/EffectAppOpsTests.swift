import AppKit
import CmuxNextApps
import Foundation
import Testing

/// `effect.sparks` and `effect.shake` (`cmux.effect.*`, scope `effect:write`): checked params, nothing
/// plays when motion is off, sparks limited per app and the shake for every app together.
@MainActor
struct EffectAppOpsTests {
    private final class Calls: @unchecked Sendable {
        var sparks: [String?] = []
        var shakes = 0
    }

    private func ops(_ calls: Calls, motion: Bool = true) -> EffectAppOps {
        EffectAppOps(
            sparks: { terminal in calls.sparks.append(terminal); return nil },
            shake: { calls.shakes += 1; return nil },
            motionAllows: { motion },
            clock: { 100 })
    }

    private func request(_ op: String, _ params: AppJSON = .object([:]), app: String = "local/power-mode") -> AppHostCapabilityRequest {
        AppHostCapabilityRequest(app: app, op: op, params: params, origin: "script")
    }

    private func reason(_ value: AppJSON) -> String? {
        value["reason"]?.stringValue
    }

    @Test func withMotionOffNothingPlaysAndNoTargetIsLookedUp() async throws {
        let calls = Calls()
        let ops = ops(calls, motion: false)
        for op in ["effect.sparks", "effect.shake"] {
            let value = try await ops.handle(request(op))
            #expect(value["shown"] == .bool(false))
            #expect(reason(value) == "reduce_motion", "\(op)")
        }
        #expect(calls.sparks.isEmpty)
        #expect(calls.shakes == 0)
    }

    @Test func sparksGoToTheNamedTerminalAndAnswerWhyNothingShowed() async throws {
        let calls = Calls()
        let ops = ops(calls)
        let value = try await ops.handle(request("effect.sparks", ["terminal": "term_abc", "intensity": 0.8, "color": "#FF8800"]))
        #expect(reason(value) == "not_visible", "no window shows term_abc here")
        #expect(calls.sparks == ["term_abc"])
        _ = try await ops.handle(request("effect.sparks", app: "local/other"))
        #expect(calls.sparks == ["term_abc", nil], "no terminal: the front window's focused one")
    }

    @Test func sparksAreLimitedPerAppAndTheShakeForEveryAppTogether() async throws {
        let calls = Calls()
        let ops = ops(calls)
        // One clock time for every call (`clock: { 100 }`): each second call falls inside the limit.
        let first = try await ops.handle(request("effect.sparks"))
        let again = try await ops.handle(request("effect.sparks"))
        let other = try await ops.handle(request("effect.sparks", app: "local/other"))
        #expect(reason(first) == "not_visible")
        #expect(reason(again) == "rate_limited")
        #expect(reason(other) == "not_visible", "another app's sparks have their own rate")
        #expect(calls.sparks.count == 2)

        let shake = try await ops.handle(request("effect.shake"))
        let otherShake = try await ops.handle(request("effect.shake", app: "local/other"))
        #expect(reason(shake) == "inactive")
        #expect(reason(otherShake) == "rate_limited", "one shake rate for every app: two apps never shake twice as often")
        #expect(calls.shakes == 1)
    }

    @Test func badParamsAreRefusedBeforeAnythingPlays() async {
        let calls = Calls()
        let ops = ops(calls)
        let refused: [(String, AppJSON)] = [
            ("effect.sparks", "now"),
            ("effect.sparks", ["terminal": "pane_1"]),
            ("effect.sparks", ["intensity": 2]),
            ("effect.sparks", ["intensity": -0.1]),
            ("effect.sparks", ["color": "orange"]),
            ("effect.sparks", ["color": "#FF88"]),
            ("effect.shake", ["intensity": 1.5]),
        ]
        for (op, params) in refused {
            await #expect(throws: AppHostCapabilityError.self, "\(op) \(params)") { try await ops.handle(request(op, params)) }
        }
        await #expect(throws: AppHostCapabilityError.self) { try await ops.handle(request("effect.confetti")) }
        #expect(calls.sparks.isEmpty)
        #expect(calls.shakes == 0)
    }

    @Test func theRouterSendsTheEffectFamilyToIt() {
        let router = AppHostCapabilities([EffectAppOps(sparks: { _ in nil }, shake: { nil })])
        #expect(router.handles("effect.sparks"))
        #expect(router.handles("effect.shake"))
        #expect(router.families.contains("effect"))
    }

    @Test func noShownTerminalMeansNoTarget() {
        #expect(EffectAppOps.target(nil, among: []) == nil)
        #expect(EffectAppOps.target("term_abc", among: []) == nil)
    }
}
