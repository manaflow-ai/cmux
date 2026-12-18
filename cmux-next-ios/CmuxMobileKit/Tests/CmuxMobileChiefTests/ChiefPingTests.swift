import Foundation
import Testing
@testable import CmuxMobileChief

/// The Cloud Chief keepalive ping. URLSession can call a ping's pong handler
/// more than once while a socket tears down; cmux INTERNAL 1.2.0
/// (20261020003123) crashed twice on 2026-10-19 with "continuation resumed
/// twice" on the NSURLSession delegate queue from this ping.
@Suite struct ChiefPingTests {
    @Test func aPongReportsTheSocketAlive() async {
        #expect(await ChiefCloudBackend.Core.ping(using: { pong in pong(nil) }))
    }

    @Test func aFailedPingReportsTheSocketDead() async {
        #expect(await !ChiefCloudBackend.Core.ping(using: { pong in pong(URLError(.networkConnectionLost)) }))
    }

    @Test func aSecondPongDuringTeardownIsIgnored() async {
        let alive = await ChiefCloudBackend.Core.ping(using: { pong in
            pong(nil)
            pong(URLError(.cancelled))
        })
        #expect(alive)
    }

    /// A socket the owner welcomes and that drops at once, again and again, backs off: a welcome
    /// is no proof the socket holds. Before, every welcome cleared the count, so the loop dialed
    /// every second for ever (1, 1, 1, ... s). A socket that held `heldAfter` starts over.
    @Test func aSocketWelcomedThenDroppedAtOnceBacksOff() {
        typealias Core = ChiefCloudBackend.Core
        var attempt = 0
        var delays: [Duration] = []
        for _ in 0 ..< 7 {
            // The loop's arithmetic per ended socket: the count after the end, its wait, one more.
            attempt = Core.attempt(after: attempt, welcomedFor: .milliseconds(100))
            delays.append(Core.retryDelay(attempt: attempt))
            attempt += 1
        }
        #expect(delays == [1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
        #expect(Core.attempt(after: 5, welcomedFor: Core.heldAfter) == 0)
        #expect(Core.attempt(after: 5, welcomedFor: nil) == 5)
    }

    @Test func pongsRacingOnTwoQueuesResumeOnce() async {
        for _ in 0..<200 {
            _ = await ChiefCloudBackend.Core.ping(using: { pong in
                DispatchQueue.global().async { pong(nil) }
                DispatchQueue.global().async { pong(URLError(.cancelled)) }
            })
        }
    }
}
