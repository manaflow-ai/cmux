import AppKit
import CmuxNextRemoteView
import Testing

@Suite struct RemoteScrollAccumulatorTests {
    @Test func fractionalDeltasAccumulateUntilTheyReachOneWireUnit() {
        var accumulator = RemoteScrollAccumulator()

        #expect(accumulator.add(deltaX: 0.004, deltaY: 0, precise: true, phase: [], momentumPhase: []) == nil)
        #expect(accumulator.add(deltaX: 0.006, deltaY: 0, precise: true, phase: [], momentumPhase: []) == .scroll(dx: 1, dy: 0, precise: true))
    }

    @Test func beginningAGestureDropsThePreviousRemainder() {
        var accumulator = RemoteScrollAccumulator()

        #expect(accumulator.add(deltaX: 0.009, deltaY: 0, precise: false, phase: [], momentumPhase: []) == nil)
        #expect(accumulator.add(deltaX: 0.002, deltaY: 0, precise: false, phase: [.began], momentumPhase: []) == nil)
        #expect(accumulator.add(deltaX: 0.008, deltaY: 0, precise: false, phase: [], momentumPhase: []) == .scroll(dx: 1, dy: 0, precise: false))
    }

    @Test func momentumBeginningAlsoDropsThePreviousRemainder() {
        var accumulator = RemoteScrollAccumulator()

        #expect(accumulator.add(deltaX: 0.009, deltaY: 0, precise: true, phase: [], momentumPhase: []) == nil)
        #expect(accumulator.add(deltaX: 0.002, deltaY: 0, precise: true, phase: [], momentumPhase: [.began]) == nil)
        #expect(accumulator.add(deltaX: 0.008, deltaY: 0, precise: true, phase: [], momentumPhase: []) == .scroll(dx: 1, dy: 0, precise: true))
    }

    @Test func endedGestureClearsRemainderBeforeTheNextGesture() {
        var accumulator = RemoteScrollAccumulator()

        #expect(accumulator.add(deltaX: 0.009, deltaY: 0, precise: true, phase: [.ended], momentumPhase: []) == nil)
        #expect(accumulator.add(deltaX: 0.002, deltaY: 0, precise: true, phase: [], momentumPhase: []) == nil)
        #expect(accumulator.add(deltaX: 0.008, deltaY: 0, precise: true, phase: [], momentumPhase: []) == .scroll(dx: 1, dy: 0, precise: true))
    }

    @Test func largeDeltasAreClampedToTheWireIntegerRange() {
        var accumulator = RemoteScrollAccumulator()

        #expect(accumulator.add(deltaX: Double(Int32.max) * 2, deltaY: Double(Int32.min) * 2, precise: false, phase: [], momentumPhase: []) == .scroll(dx: Int32.max, dy: Int32.min, precise: false))
    }

    @Test func phasedEventsCarryTheRawPhaseBitsAndZeroDeltaTransitions() {
        var accumulator = RemoteScrollAccumulator()

        #expect(accumulator.addPhased(deltaX: 0, deltaY: 0, precise: true, phase: [.mayBegin], momentumPhase: []) == .scrollPhased(dx: 0, dy: 0, precise: true, phase: 32, momentum: 0))
        #expect(accumulator.addPhased(deltaX: 0, deltaY: 1.5, precise: true, phase: [.began], momentumPhase: []) == .scrollPhased(dx: 0, dy: 150, precise: true, phase: 1, momentum: 0))
        #expect(accumulator.addPhased(deltaX: 0, deltaY: 0.004, precise: true, phase: [.changed], momentumPhase: []) == .scrollPhased(dx: 0, dy: 0, precise: true, phase: 4, momentum: 0))
        #expect(accumulator.addPhased(deltaX: 0, deltaY: 0, precise: true, phase: [.ended], momentumPhase: []) == .scrollPhased(dx: 0, dy: 0, precise: true, phase: 8, momentum: 0))
        #expect(accumulator.addPhased(deltaX: 0, deltaY: 4, precise: true, phase: [], momentumPhase: [.began]) == .scrollPhased(dx: 0, dy: 400, precise: true, phase: 0, momentum: 1))
        #expect(accumulator.addPhased(deltaX: 0, deltaY: 0, precise: true, phase: [], momentumPhase: [.ended]) == .scrollPhased(dx: 0, dy: 0, precise: true, phase: 0, momentum: 8))
    }

    @Test func aPhaselessWheelThatMovesNothingSendsNothingPhased() {
        var accumulator = RemoteScrollAccumulator()

        #expect(accumulator.addPhased(deltaX: 0.004, deltaY: 0, precise: false, phase: [], momentumPhase: []) == nil)
        #expect(accumulator.addPhased(deltaX: 0.006, deltaY: 0, precise: false, phase: [], momentumPhase: []) == .scrollPhased(dx: 1, dy: 0, precise: false, phase: 0, momentum: 0))
    }

    @Test func aHostWithoutScrollPhasesGetsPlainScrollsAndNoEmptyOnes() {
        #expect(RemoteInputEvent.scrollPhased(dx: 3, dy: -4, precise: true, phase: 4, momentum: 0).withoutScrollPhase == .scroll(dx: 3, dy: -4, precise: true))
        #expect(RemoteInputEvent.scrollPhased(dx: 0, dy: 0, precise: true, phase: 8, momentum: 0).withoutScrollPhase == nil)
        #expect(RemoteInputEvent.pointer(x: 1, y: 2).withoutScrollPhase == .pointer(x: 1, y: 2))
    }
}
