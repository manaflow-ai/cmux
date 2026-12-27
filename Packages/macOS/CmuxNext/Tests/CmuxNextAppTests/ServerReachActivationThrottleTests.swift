import CmuxNextCloud
import CmuxNextDaemonService
@testable import CmuxNextDaemon
import CmuxNextHostedChief
import CmuxNextRemote
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextApp

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ServerReachActivationThrottleTests {
    @Test func activationRefreshGateRespectsMinIntervalAndReset() {
        var gate = ActivationRefreshGate(minInterval: .seconds(60))
        let start = ContinuousClock.now
        #expect(gate.shouldRefreshOnActivation(now: start))

        gate.recordCompleted(at: start)
        #expect(!gate.shouldRefreshOnActivation(now: start.advanced(by: .seconds(10))))
        #expect(!gate.shouldRefreshOnActivation(now: start.advanced(by: .seconds(59))))
        #expect(gate.shouldRefreshOnActivation(now: start.advanced(by: .seconds(60))))

        gate.reset()
        #expect(gate.shouldRefreshOnActivation(now: start.advanced(by: .seconds(1))))
    }

    @Test func serverReachSkipsRapidActivationRefreshesAndRetriesAfterFailure() async {
        let root = URL(fileURLWithPath: "/private/tmp/cn-reach-throttle-" + String(UUID().uuidString.prefix(8)))
        let home = DaemonService()
        let machines = MachineRegistry(local: home)
        var currentTime = ContinuousClock.now
        var shouldFail = false
        var readCount = 0
        var linkCount = 0

        let service = ServerReachService(
            machines: machines,
            mainWork: MainWorkScheduler(budget: MainFrameBudget()),
            call: { _, body in
                if shouldFail { throw FeedServiceError.signedOut }
                let op = body["op"] as? String ?? ""
                if op == "chief.list" {
                    readCount += 1
                    return ["value": ["chiefs": []]]
                }
                if op == "team.hosts.list" {
                    return ["value": ["hosts": []]]
                }
                throw FeedServiceError.badReply
            },
            signedInUser: { "fixture-user" },
            paths: .init(root: root.appendingPathComponent("links")),
            binary: nil,
            linkPeers: {
                linkCount += 1
                return nil
            },
            activationMinInterval: .seconds(60),
            now: { currentTime }
        )
        defer { service.stop() }

        // First read completes and arms the 60 s activation cooldown.
        await service.read()
        #expect(readCount == 1)
        #expect(linkCount == 1)

        // Rapid activation within 60 s does not start another read.
        currentTime = currentTime.advanced(by: .seconds(15))
        service.refreshOnActivation()
        await Task.yield()
        #expect(readCount == 1)
        #expect(linkCount == 1)

        // Activation at or past 60 s starts a refresh and waits for the task to settle completely.
        currentTime = currentTime.advanced(by: .seconds(45))
        service.refreshOnActivation()
        for _ in 0..<200 where readCount < 2 || service.isReading { await Task.yield() }
        #expect(readCount == 2)
        #expect(linkCount == 2)
        #expect(!service.isReading)

        // A failed read does not advance lastCompleted, so the very next activation retries.
        currentTime = currentTime.advanced(by: .seconds(60))
        shouldFail = true
        await service.read()
        shouldFail = false
        currentTime = currentTime.advanced(by: .seconds(1))
        service.refreshOnActivation()
        for _ in 0..<200 where readCount < 3 || service.isReading { await Task.yield() }
        #expect(readCount == 3)
        #expect(!service.isReading)
    }
}
