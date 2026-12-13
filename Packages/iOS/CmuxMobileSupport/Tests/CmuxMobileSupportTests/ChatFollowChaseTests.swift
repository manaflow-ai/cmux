#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation  // Linux: Foundation declares CGFloat, CGPoint, CGSize and CGRect
#endif
import Testing
@testable import CmuxMobileSupport

/// `ChatFollowChase` (I57, I58): a chat that follows its newest row moves there on a spring, a line
/// or a block at a time, never in one frame; rows that draw shorter leave their room until the
/// content is still; Jump to bottom is the same chase.
struct ChatFollowChaseTests {
    private static let frame = 1.0 / 60

    /// Frames until the chase rests, and the largest step a frame took.
    private static func run(_ chase: inout ChatFollowChase, from start: CGFloat, to target: CGFloat,
                            maxLag: CGFloat = .infinity) -> (frames: Int, largest: CGFloat, path: [CGFloat]) {
        var y = start
        var largest: CGFloat = 0
        var path: [CGFloat] = []
        for index in 1...600 {
            let next = chase.step(from: y, toward: target, dt: frame, maxLag: maxLag)
            largest = max(largest, abs(next - y))
            y = next
            path.append(y)
            if chase.isAtRest(y, target: target) { return (index, largest, path) }
        }
        return (600, largest, path)
    }

    @Test func aStreamedLineRisesOverSeveralFrames() {
        // The stress trace's follow steps: a 20 pt line used to move the transcript 20 pt in a frame.
        var chase = ChatFollowChase(mode: .rise)
        let run = Self.run(&chase, from: 0, to: 20)
        #expect(run.frames >= 8, "frames: \(run.frames)")
        #expect(run.largest < 5, "largest step \(run.largest)")
        #expect(run.path.last == 20)
        #expect(zip(run.path, run.path.dropFirst()).allSatisfy { $0 <= $1 }, "never back: \(run.path)")
    }

    @Test func aBlockRisesWithoutAJump() {
        // 144 pt: a code block landing at once (trace t=67.19).
        var chase = ChatFollowChase(mode: .rise)
        let run = Self.run(&chase, from: 0, to: 144)
        #expect(run.largest < 30, "largest step \(run.largest)")
        #expect(run.frames * 1000 / 60 < 450, "rests in \(run.frames) frames")
    }

    @Test func aFollowNeverMovesDown() {
        // Rows that drew shorter (trace t=63.18, -32 pt): the follow holds that room.
        var chase = ChatFollowChase(mode: .rise)
        let y = chase.step(from: 920, toward: 888, dt: Self.frame)
        #expect(y == 920)
        #expect(chase.velocity == 0)
        #expect(ChatFollowStep(y: 920, target: 888) == .holds(32))
        #expect(ChatFollowStep(y: 880, target: 900) == .rises(20))
        #expect(ChatFollowStep(y: 900, target: 900.1) == .rests)
    }

    @Test func heldRoomGlidesBackOnceSettled() {
        var chase = ChatFollowChase(mode: .settle)
        let run = Self.run(&chase, from: 920, to: 888)
        #expect(run.path.last == 888)
        #expect(run.largest < 5, "largest step \(run.largest)")
        #expect(zip(run.path, run.path.dropFirst()).allSatisfy { $0 >= $1 }, "one way: \(run.path)")
    }

    @Test func growthDuringTheChaseKeepsItsSpeed() {
        // A streaming reply: a 20 pt line every 80 ms. The view trails the newest line by about a
        // line and never moves more than a few points a frame.
        var chase = ChatFollowChase(mode: .rise)
        var y: CGFloat = 0
        var target: CGFloat = 0
        var largest: CGFloat = 0
        var lag: CGFloat = 0
        for index in 0..<240 {
            if index % 5 == 0 { target += 20 }
            let next = chase.step(from: y, toward: target, dt: Self.frame)
            #expect(next >= y)
            largest = max(largest, next - y)
            y = next
            lag = max(lag, target - y)
        }
        #expect(largest < 8, "largest step \(largest)")
        #expect(lag < 40, "trails by \(lag)")
    }

    @Test func aFollowTrailsAtMostMaxLag() {
        // A whole screen of rows at once: the excess over three quarters of a screen moves at once.
        var chase = ChatFollowChase(mode: .rise)
        let first = chase.step(from: 0, toward: 2000, dt: Self.frame, maxLag: 655)
        #expect(2000 - first <= 655)
    }

    @Test func aJumpAnimatesTheLastScreen() {
        // Jump to bottom's chase after its cut (one screen short of the newest row).
        var chase = ChatFollowChase(mode: .jump)
        let run = Self.run(&chase, from: 0, to: 874)
        #expect(run.path.last == 874)
        #expect(run.frames >= 20, "frames \(run.frames)")
        #expect(run.largest < ChatFollowStepMeter.jumpSnap, "largest step \(run.largest)")
        #expect(zip(run.path, run.path.dropFirst()).allSatisfy { $0 <= $1 }, "never past and back: \(run.path)")
    }

    @Test func aJumpWhoseTargetMovesBackStopsThereWithoutOvershoot() {
        // Rows measured shorter under the jump: the target comes back toward the drawn offset.
        var chase = ChatFollowChase(mode: .jump)
        var y: CGFloat = 0
        for _ in 0..<10 { y = chase.step(from: y, toward: 874, dt: Self.frame) }
        let target = y - 10
        let next = chase.step(from: y, toward: target, dt: Self.frame)
        #expect(next <= y && next >= target)
        let run = Self.run(&chase, from: next, to: target)
        #expect(run.path.last == target)
    }

    @Test func aHitchAdvancesAsOneFrame() {
        // A 300 ms main-thread stall: the chase goes on from where it was drawn, not to the end.
        var chase = ChatFollowChase(mode: .jump)
        let next = chase.step(from: 0, toward: 874, dt: 0.3)
        #expect(next < 874 * 0.5, "after a hitch: \(next)")
    }

    // MARK: Meter

    @Test func theMeterCountsAJumpThatSnaps() {
        var meter = ChatFollowStepMeter()
        meter.add(time: 0, motion: .none, offset: 2893)
        meter.add(time: 0.016, motion: .jump, offset: 2893)
        meter.add(time: 0.033, motion: .jump, offset: 3557)
        meter.add(time: 0.05, motion: .none, offset: 3557)
        #expect(meter.jumps == 1)
        #expect(meter.snaps == 1)
        #expect(meter.jumpLargest == 664)
    }

    @Test func theMeterPassesAJumpThatAnimates() {
        var meter = ChatFollowStepMeter()
        var chase = ChatFollowChase(mode: .jump)
        var y: CGFloat = 0
        // The reader far up, then the jump: its first frame holds the cut to one screen short of
        // the newest row (not judged), the chase draws the rest.
        meter.add(time: 0, motion: .none, offset: -2400)
        meter.add(time: Self.frame, motion: .jump, offset: 0)
        for index in 2...61 {
            y = chase.step(from: y, toward: 874, dt: Self.frame)
            meter.add(time: Double(index) * Self.frame, motion: .jump, offset: y)
        }
        meter.add(time: 62 * Self.frame, motion: .none, offset: y)
        #expect(meter.jumps == 1)
        #expect(meter.snaps == 0, "\(meter.log)")
        #expect(meter.jumpFrames == 61)
    }

    @Test func theMeterJudgesFollowFrames() {
        var meter = ChatFollowStepMeter()
        meter.add(time: 0, motion: .follow, offset: 0)
        meter.add(time: 0.016, motion: .follow, offset: 3)
        meter.add(time: 0.033, motion: .follow, offset: 147)
        #expect(meter.followFrames == 2)
        #expect(meter.followLargest == 144)
        #expect(meter.snaps == 1)
    }

    @Test func theMeterPassesAJumpDrawnAtUnevenFrames() {
        // The after-pro trace (17 Pro simulator, 2026-12-04): the chase's steps as a loaded main
        // thread drew them, 33 and 17 ms frames by turns. Animated, not a snap.
        var meter = ChatFollowStepMeter()
        meter.add(time: 0, motion: .none, offset: 1130)
        meter.add(time: 0.09, motion: .jump, offset: 2532.67)
        var y: CGFloat = 2532.67
        for (index, step) in [137.33, 120, 156.33, 67.67, 111, 44, 69, 26.33, 39.67, 14.67, 22, 8, 6.33, 5.33, 4.34, 6, 2.33].enumerated() {
            y += step
            meter.add(time: 0.1 + Double(index) * 0.025, motion: .jump, offset: y)
        }
        meter.add(time: 0.6, motion: .none, offset: y)
        #expect(meter.jumps == 1)
        #expect(abs(meter.jumpLargest - 156.33) < 0.01)
        #expect(meter.snaps == 0, "\(meter.log)")
    }

    @Test func theMeterJudgesAFollowByItsTwoFrameMean() {
        // A late frame drew two chase steps at once (52 then 62 pt): the rise's speed, not a snap.
        var meter = ChatFollowStepMeter()
        var y: CGFloat = 2787
        meter.add(time: 0, motion: .follow, offset: y)
        for (index, step) in [4.34, 52.33, 62, 24.33].enumerated() {
            y += step
            meter.add(time: Double(index + 1) * 0.025, motion: .follow, offset: y)
        }
        #expect(meter.snaps == 0, "\(meter.log)")
        // A row landing in one frame among still ones still snaps (I58).
        meter.add(time: 0.2, motion: .follow, offset: y)
        meter.add(time: 0.22, motion: .follow, offset: y + 136)
        #expect(meter.snaps == 1, "\(meter.log)")
    }
}
