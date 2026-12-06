import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// The DEBUG open bench sends exactly the requests each way of opening Chief sends, in its round trips.
@Suite(.timeLimit(.minutes(1))) struct ChiefOpenBenchTests {
    @Test func eachOpeningSendsItsRequestsAndIsTimed() async throws {
        let daemon = FakeDaemon()
        let writes = WriteLog()
        let link = MockMacLink { _, request in
            writes.add(request)
            return daemon.respond(request)
        }
        let report = await ChiefOpenBench.run(link: link, runs: 2)
        #expect(report.error == nil)
        #expect(Set(report.timings.keys) == ["five", "three", "two"])
        #expect(report.timings.values.allSatisfy { $0.runs == 2 && $0.p95Ms >= $0.p50Ms })
        // Per open: five reads the list twice; five and three ask for the tail-1 state and the store's page,
        // two for the one opening page. Nothing else (no history sync read: it is the same in all three).
        let commands = writes.commands
        #expect(commands.filter { $0 == "conversation-list" }.count == 2 * (2 + 1 + 1))
        #expect(commands.filter { $0 == "subscribe" }.count == 2 * 3)
        #expect(commands.filter { $0 == "conversation-snapshot" }.count == 2 * (2 + 2 + 1))
        #expect(writes.tails.filter { $0 == 100 }.count == 2)
        #expect(writes.tails.filter { $0 == 50 }.count == 4)
        #expect(writes.tails.filter { $0 == 1 }.count == 4)
    }

    @Test func percentilesReadTheSortedSamples() {
        #expect(ChiefOpenBench.percentile([], 0.5) == 0)
        #expect(ChiefOpenBench.percentile([30, 10, 20], 0.5) == 20)
        #expect(ChiefOpenBench.percentile(Array(stride(from: 1.0, through: 100, by: 1)), 0.95) == 95)
    }
}

/// Every request line the mock link received, in order.
final class WriteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var tailList: [Int] = []
    func add(_ request: Data) {
        let object = (try? JSONSerialization.jsonObject(with: request.dropLast()) as? [String: Any]) ?? [:]
        lock.withLock {
            lines.append(object["cmd"] as? String ?? "")
            if let tail = object["tail"] as? Int { tailList.append(tail) }
        }
    }
    var commands: [String] { lock.withLock { lines } }
    /// Each snapshot's `tail`, in order.
    var tails: [Int] { lock.withLock { tailList } }
}
