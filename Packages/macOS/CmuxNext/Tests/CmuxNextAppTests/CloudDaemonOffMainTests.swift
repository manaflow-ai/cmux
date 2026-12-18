@testable import CmuxNextCloud
import Foundation
import Testing

/// hang-watch ca46ca1acf (cosmic-gray, 2026-11-29 and 2026-12-01, 3.17 s and 2.81 s): `CloudDaemon.daemon` was
/// main-actor isolated (the package's default isolation), so the request's and the answer's
/// `JSONSerialization` ran on the main thread and a large body held it. The call must finish with the main actor
/// held the whole time, and a large answer must not stall the main actor.
@Suite(.serialized)
struct CloudDaemonOffMainTests {
    /// A body string the size of a large Cloud answer (tens of MB once escaped).
    nonisolated static let bigText = String(repeating: "line \"quoted\" \\ tab\t é\n", count: 1_500_000)

    nonisolated static func api(answer: Data) -> CloudDaemon {
        var api = CloudDaemon.workerMachines(baseURL: URL(string: "https://owner.standin.invalid") ?? URL(fileURLWithPath: "/"),
                                                accessToken: { "access" }, teamID: { "team_cmux" })
        api.daemonCall = { _, _ in answer }
        return api
    }

    nonisolated static func bigAnswer() throws -> Data {
        var line = try JSONSerialization.data(withJSONObject: ["ok": true, "body": ["log": bigText, "items": [bigText]]])
        line.append(0x0A)
        return line
    }

    /// Before: the call waited for the main actor, so with main held it never ran (the 10 s bound passed).
    /// After: no part of it needs the main actor.
    @MainActor @Test func daemonCallFinishesWhileTheMainActorIsHeld() throws {
        let done = OffMainFlag()
        let api = Self.api(answer: try Self.bigAnswer())
        Task.detached {
            let body = try? await api.daemon("machines.list", ["text": Self.bigText], timeout: .seconds(30))
            done.set(body?.isEmpty == false)
        }
        // Hold the main actor (no suspension) until the call answers or 10 s pass.
        let deadline = Date().addingTimeInterval(10)
        while done.value == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        #expect(done.value == true, "CloudDaemon.daemon needed the main actor to finish")
    }

    /// The longest main-actor gap while a large call is in flight, against the cost of the same JSON on one thread.
    @MainActor @Test func largeAnswerDoesNotStallTheMainActor() async throws {
        let answer = try Self.bigAnswer()
        let api = Self.api(answer: answer)
        let start = ContinuousClock.now
        _ = try JSONSerialization.data(withJSONObject: try JSONSerialization.jsonObject(with: answer))
        let jsonCost = ContinuousClock.now - start

        let call = Task.detached { try await api.daemon("machines.list", ["text": Self.bigText], timeout: .seconds(30)) }
        var longest = Duration.zero
        var last = ContinuousClock.now
        let finished = OffMainFlag()
        Task.detached { _ = try? await call.value; finished.set(true) }
        while finished.value == nil {
            try await Task.sleep(for: .milliseconds(2))
            let now = ContinuousClock.now
            longest = max(longest, now - last)
            last = now
        }
        _ = try await call.value
        print("ca46ca1acf: json cost \(jsonCost), longest main-actor gap during the call \(longest)")
        // Off main the gap is scheduling noise; on main it is at least the JSON cost.
        if jsonCost > .milliseconds(100) { #expect(longest < jsonCost / 2) }
    }
}

private nonisolated final class OffMainFlag: @unchecked Sendable {
    // @unchecked: `stored` is read and written only under `lock`.
    private let lock = NSLock()
    private var stored: Bool?
    var value: Bool? { lock.withLock { stored } }
    func set(_ value: Bool) { lock.withLock { stored = value } }
}
