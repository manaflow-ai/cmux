import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Retries and polls that spend data while nobody looks (``QuietRetry``). Leo,
/// 2026-11-30: "i saw that my cellular data had like 40gb of the cmux internal thing".
@MainActor
@Suite struct QuietRetryTests {
    let mac = LinkMachine.Target(macID: "m1", name: "Studio", isOnline: true)

    @Test func pathCostPrefersLowDataMode() {
        #expect(PathCost.of(expensive: false, constrained: false) == .free)
        #expect(PathCost.of(expensive: true, constrained: false) == .expensive)
        #expect(PathCost.of(expensive: true, constrained: true) == .constrained)
        #expect(PathCost.of(expensive: false, constrained: true) == .constrained)
    }

    @Test func floorDoublesToTheCap() {
        #expect((1...9).map { QuietRetry.floorSeconds(retry: $0, cost: .free) } == Array(repeating: 0, count: 9))
        #expect((1...9).map { QuietRetry.floorSeconds(retry: $0, cost: .expensive) } == [1, 2, 4, 8, 16, 32, 60, 60, 60])
        #expect((1...9).map { QuietRetry.floorSeconds(retry: $0, cost: .constrained) } == [1, 2, 4, 8, 16, 32, 64, 120, 120])
        #expect(QuietRetry.seconds(5, retry: 1, cost: .free, backgrounded: false) == 5)
        #expect(QuietRetry.seconds(5, retry: 1, cost: .free, backgrounded: true) == 60)
        #expect(QuietRetry.seconds(5, retry: 6, cost: .expensive, backgrounded: false) == 32)
    }

    /// The link's retry waits: `count` failed dials in a row after the first.
    func linkWaits(quiet: Bool, cost: PathCost, background: Bool, hold: Bool = false, count: Int = 30) -> [Duration] {
        var machine = LinkMachine(transport: .webRTC)
        machine.quietRetry = quiet
        machine.pathCost = cost
        _ = machine.handle(.target(mac))
        if hold { _ = machine.handle(.holdAwake) }
        if background { _ = machine.handle(.background) }
        var out: [Duration] = []
        var effects = machine.handle(.dialFailed(generation: 1, reason: "x"))
        for _ in 0..<count {
            guard case .dial(let gen, _, _)? = effects.first else { break }
            let failed = machine.handle(.dialFailed(generation: gen, reason: "x"))
            guard case .scheduleRetry(let next, let after)? = failed.first else { break }
            out.append(after)
            effects = machine.handle(.retryDue(generation: next))
        }
        return out
    }

    /// Dials in the first five minutes of an outage, from the waits.
    func dialsIn(_ window: Duration, _ waits: [Duration]) -> Int {
        var elapsed: Duration = .zero
        var dials = 2 // the first dial and its silent retry
        for wait in waits {
            elapsed += wait
            if elapsed > window { break }
            dials += 1
        }
        return dials
    }

    @Test func offIsTheOldSchedule() {
        let old = linkWaits(quiet: false, cost: .expensive, background: false)
        #expect(linkWaits(quiet: true, cost: .free, background: false) == old)
        #expect(old.prefix(5) == [.seconds(1), .seconds(2), .seconds(2), .seconds(3), .seconds(3)])
    }

    @Test func expensivePathBacksOffWithJitter() {
        let waits = linkWaits(quiet: true, cost: .expensive, background: false)
        let floors = [1, 2, 4, 8, 16, 32, 60, 60]
        for (index, floor) in floors.enumerated() {
            let wait = waits[index]
            #expect(wait >= .milliseconds(Int64(floor) * 800) && wait <= .milliseconds(Int64(floor) * 1200), "\(index): \(wait)")
        }
        let old = dialsIn(.seconds(300), linkWaits(quiet: false, cost: .expensive, background: false))
        let quiet = dialsIn(.seconds(300), waits)
        print("bg-quiet: link dials in a 5 min outage on cellular: \(old) -> \(quiet)")
        #expect(quiet < old / 2)
    }

    @Test func backgroundWaitsAMinuteUnlessHeldAwake() {
        let waits = linkWaits(quiet: true, cost: .free, background: true)
        #expect(waits.allSatisfy { $0 >= .seconds(60) })
        let held = linkWaits(quiet: true, cost: .free, background: true, hold: true)
        #expect(held == linkWaits(quiet: false, cost: .free, background: true, hold: true))
        print("bg-quiet: link dials in a 5 min background outage: \(dialsIn(.seconds(300), linkWaits(quiet: false, cost: .free, background: true))) -> \(dialsIn(.seconds(300), waits))")
    }

    @Test func presenceDelayQuiets() {
        let listener = PresenceListener(clock: LinkTestClock(), signalRequest: { URLRequest(url: URL(string: "https://example.invalid")!) },
                                        fetchMacs: { [] }, makeSocket: { _ in fatalError("unused") }, onUpdate: { _ in })
        listener.quietRetry = false
        #expect(listener.quietDelay(.seconds(5)) == .seconds(5))
        listener.quietRetry = true
        listener.pathCost = { .free }
        #expect(listener.quietDelay(.seconds(5)) == .seconds(5))
        listener.backgrounded = true
        #expect(listener.quietDelay(.seconds(5)) == .seconds(60))
        listener.backgrounded = false
        listener.pathCost = { .expensive }
        listener.jitter = { 0 }
        // `failures` is 0 here: the first retry's floor is 1 s, under the 5 s step.
        #expect(listener.quietDelay(.seconds(5)) == .seconds(5))
    }

    @Test func discoveryWaitsScaleOnPaidPaths() async {
        var perHour: [Int: Int] = [:]
        for factor in [1, 2] {
            let rig = BackgroundDiscoveryTests.Rig()
            rig.online = true
            rig.poll.waitFactor = { factor }
            rig.start()
            await rig.run(for: BackgroundDiscoveryTests.hour)
            perHour[factor] = rig.looks
            rig.finish()
        }
        print("bg-quiet: discovery looks per foreground hour, Mac online, free -> cellular: \(perHour[1]!) -> \(perHour[2]!)")
        #expect((120...121).contains(perHour[1]!))
        #expect((60...61).contains(perHour[2]!))
    }
}
