@testable import CmuxNextDesign
import Testing

/// `perf.drive.jump`'s schedule, without a display (goal jump-to-bottom-instant).
@Suite struct PerfJumpDrivePlanTests {
    private func run(_ plan: inout JumpDrivePlan, frames: Int, dt: Double) -> [JumpDrivePlan.Step] {
        var steps = plan.advance(by: 0)
        for _ in 0..<frames where !plan.isDone { steps += plan.advance(by: dt) }
        return steps
    }

    @Test func eachJumpScrollsAwayThenRestsThenPressesEnd() {
        var plan = JumpDrivePlan(count: 2, interval: 1, awayPx: 3_000)
        let steps = run(&plan, frames: 600, dt: 1.0 / 120)
        #expect(plan.isDone)
        #expect(steps.filter { $0 == .end }.count == 2)
        // Per jump: one began phase first, one ended phase before its End, and every pixel of `awayPx`.
        var pixels = 0
        var phases: [Int64] = []
        for step in steps {
            switch step {
            case .scroll(let delta, let phase):
                pixels += Int(delta)
                if phase != 2 { phases.append(phase) }
            case .end:
                #expect(pixels == 3_000)
                #expect(phases == [1, 4])
                (pixels, phases) = (0, [])
            }
        }
    }

    @Test func endWaitsForTheScrollAndTheRest() {
        var plan = JumpDrivePlan(count: 1, interval: 2, awayPx: 1_000)
        var at = 0.0
        var endAt: Double?
        _ = plan.advance(by: 0)
        while !plan.isDone {
            at += 1.0 / 60
            if plan.advance(by: 1.0 / 60).contains(.end) { endAt = at }
        }
        let rest = JumpDrivePlan.awaySeconds + JumpDrivePlan.restSeconds
        #expect(endAt.map { $0 >= rest - 1e-9 && $0 < rest + 1.0 / 60 } == true)
    }

    @Test func aLateFrameStillSendsTheWholeScrollBeforeEnd() {
        var plan = JumpDrivePlan(count: 1, interval: 1, awayPx: 500)
        _ = plan.advance(by: 0)
        let steps = plan.advance(by: 0.9)
        #expect(steps == [.scroll(500, 2), .scroll(0, 4), .end])
    }

    @Test func theIntervalCoversTheScrollAndRest() {
        let plan = JumpDrivePlan(count: 1, interval: 0.1, awayPx: 500)
        #expect(plan.interval >= JumpDrivePlan.awaySeconds + JumpDrivePlan.restSeconds)
    }
}
