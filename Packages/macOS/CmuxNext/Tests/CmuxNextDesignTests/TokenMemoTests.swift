import Foundation
import Observation
@testable import CmuxNextDesign
import Testing

/// `TokenMemo` (the composite design tokens a layout reads many times a frame): one compute until an input changes,
/// never a stale value, and a tracking caller that read a kept value still hears the change.
@MainActor @Suite(.serialized) struct TokenMemoTests {
    @Observable final class Input {
        var value = 1
    }

    nonisolated final class Fired: @unchecked Sendable {
        var count = 0
    }

    /// Lets the main queue run, so a drop's settling window closes.
    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    @Test func keepsTheValueUntilAnInputChanges() async {
        let input = Input(), memo = TokenMemo<Int>()
        var computes = 0
        let read = { memo.value { computes += 1; return input.value * 10 } }
        #expect(read() == 10 && read() == 10)
        #expect(computes == 1)

        input.value = 2
        // Before the main queue turns: computed fresh once, kept for this turn.
        #expect(read() == 20 && read() == 20)
        #expect(computes == 2)

        // The turn ends with one recompute that confirms it; then it is kept.
        await mainTurn()
        #expect(computes == 3)
        #expect(read() == 20 && read() == 20)
        #expect(computes == 3)

        // Still tracked after the settle: the next change is seen.
        input.value = 3
        await mainTurn()
        #expect(read() == 30)
    }

    /// A read inside the change's `willSet` sees the old value; the turn's end corrects it and tells the memo's readers.
    @Test func aReadBeforeTheChangeLandsIsCorrectedAtTheTurnsEnd() async {
        nonisolated(unsafe) let input = Input()
        let memo = TokenMemo<Int>()
        let read = { memo.value { input.value } }
        #expect(read() == 1)
        await mainTurn()
        let inWillSet = Fired()
        withObservationTracking { _ = input.value } onChange: {
            MainActor.assumeIsolated { inWillSet.count = memo.value { input.value } }
        }
        let fired = Fired()
        _ = withObservationTracking { read() } onChange: { fired.count += 1 }
        input.value = 7
        #expect(inWillSet.count == 1)
        #expect(fired.count == 1)
        await mainTurn()
        #expect(read() == 7)
        let refired = Fired()
        _ = withObservationTracking { read() } onChange: { refired.count += 1 }
        input.value = 8
        #expect(refired.count == 1)
        await mainTurn()
        #expect(read() == 8)
    }

    /// A second write in the same turn, after a read kept the first one's value, drops it again.
    @Test func aSecondWriteInTheTurnDropsTheKeptValue() async {
        let input = Input(), memo = TokenMemo<Int>()
        let read = { memo.value { input.value } }
        #expect(read() == 1)
        await mainTurn()
        input.value = 2
        #expect(read() == 2)
        input.value = 3
        #expect(read() == 3)
        await mainTurn()
        #expect(read() == 3)
    }

    @Test func aCallerThatReadAKeptValueHearsTheChange() async {
        let input = Input(), memo = TokenMemo<Int>()
        _ = memo.value { input.value }
        await mainTurn()
        let fired = Fired()
        let seen = withObservationTracking { memo.value { input.value } } onChange: { fired.count += 1 }
        #expect(seen == 1)
        input.value = 5
        #expect(fired.count == 1)
        #expect(memo.value { input.value } == 5)
    }

    /// A value kept in a scoped density while a change lands is read again after the turn, never confirmed outside the scope.
    @Test func aValueKeptInAScopeWhileAChangeLandsIsReadAgain() async {
        let input = Input(), memo = TokenMemo<String>()
        let scoped = DensityPreset.allCases.map(\.tokens).first { $0.id != DesignSettings.shared.densityTokens.id }!
        let read = { memo.value { "\(Metrics.tokens.id) \(input.value)" } }
        _ = read()
        await mainTurn()
        input.value = 2
        DensityTokens.$scoped.withValue(scoped) { #expect(read() == "\(scoped.id) 2") }
        await mainTurn()
        #expect(read() == "\(DesignSettings.shared.densityTokens.id) 2")
        DensityTokens.$scoped.withValue(scoped) { #expect(read() == "\(scoped.id) 2") }
    }

    /// A value first read in a scoped density still follows the app's density once it is read outside the scope. The
    /// scoped read never reads `densityTokens`, so the registration it armed does not watch it.
    @Test func aDensityChangeAfterAScopedReadIsSeen() {
        let design = DesignSettings.shared, saved = design.densityTokens
        defer { design.densityTokens = saved }
        let others = DensityPreset.allCases.map(\.tokens).filter { $0.id != saved.id }
        let memo = TokenMemo<String>()
        let read = { memo.value { Metrics.tokens.id } }
        DensityTokens.$scoped.withValue(others[0]) { #expect(read() == others[0].id) }
        #expect(read() == saved.id)
        design.densityTokens = others[1]
        #expect(read() == others[1].id, "kept \(read()) after the app's density changed")
    }

    /// Only a change of scope arms a registration again; reads in the same scope keep the one they have.
    @Test func onlyAChangeOfScopeArmsAgain() {
        let app = DesignSettings.shared.densityTokens
        let scoped = DensityPreset.allCases.map(\.tokens).first { $0.id != app.id }!
        let memo = TokenMemo<String>()
        let read = { memo.value { Metrics.tokens.id } }
        for _ in 0..<10 { #expect(read() == app.id) }
        #expect(memo.computes == 1 && memo.armings == 1)
        DensityTokens.$scoped.withValue(scoped) { for _ in 0..<10 { #expect(read() == scoped.id) } }
        #expect(memo.computes == 2 && memo.armings == 2)
        for _ in 0..<10 { #expect(read() == app.id) }
        #expect(memo.computes == 3 && memo.armings == 3)
    }

    @Test func aScopedDensityIsNeverKept() {
        let memo = TokenMemo<String>()
        #expect(memo.value { Metrics.tokens.id } == DesignSettings.shared.densityTokens.id)
        let scoped = DensityPreset.allCases.map(\.tokens).first { $0.id != DesignSettings.shared.densityTokens.id }!
        DensityTokens.$scoped.withValue(scoped) {
            #expect(memo.value { Metrics.tokens.id } == scoped.id)
        }
        #expect(memo.value { Metrics.tokens.id } == DesignSettings.shared.densityTokens.id)
    }
}
