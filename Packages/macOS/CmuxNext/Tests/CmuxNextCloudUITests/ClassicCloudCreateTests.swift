import CmuxNextCloud
@testable import CmuxNextCloudUI
import Foundation
import Testing

/// One press of Create makes, and bills, one machine: whatever Classic's answers do on the way.
@MainActor @Suite struct ClassicCloudCreateTests {
    /// Answers each call from a script and keeps what was asked.
    private actor Classic {
        private var answers: [Result<String, CloudAPIError>]
        private(set) var asked: [(verb: String, key: String)] = []
        init(_ answers: [Result<String, CloudAPIError>]) { self.answers = answers }

        func answer(_ verb: String, _ key: String) throws -> Data {
            asked.append((verb, key))
            return Data(try answers.removeFirst().get().utf8)
        }

        nonisolated var vms: CloudClassicVMs {
            CloudClassicVMs { args, _ in try await self.answer(args["verb"] as? String ?? "", args["idempotency_key"] as? String ?? "") }
        }
    }

    private let made = Result<String, CloudAPIError>.success(#"{"id":"vm1","name":"box","status":"running","stage":"ready"}"#)
    private func refused(_ status: Int, _ code: String?) -> CloudAPIError { .http(status: status, code: code, message: nil) }

    @Test func aRetryNamesTheSamePressWhileTheFirstMayStillRun() async throws {
        for lost in [CloudAPIError.timedOut("x"), .transport("x"), refused(409, "vm_create_in_progress"), refused(409, "vm_operation_in_progress"), refused(502, nil)] {
            let classic = Classic([.failure(lost), made]), create = ClassicCloudCreate(.init(name: "box"))
            await #expect(throws: CloudAPIError.self) { try await create.make(with: classic.vms) }
            _ = try await create.make(with: classic.vms)
            let keys = await classic.asked.map(\.key)
            #expect(keys.count == 2 && keys[0] == keys[1], "\(lost)")
        }
    }

    @Test func aDefiniteNoMakesTheRetryANewRequest() async throws {
        for no in [refused(500, "vm_create_failed"), refused(402, "vm_limit_exceeded"), refused(403, nil)] {
            let classic = Classic([.failure(no), made]), create = ClassicCloudCreate(.init(name: "box"))
            await #expect(throws: CloudAPIError.self) { try await create.make(with: classic.vms) }
            _ = try await create.make(with: classic.vms)
            let keys = await classic.asked.map(\.key)
            #expect(keys.count == 2 && keys[0] != keys[1], "\(no)")
        }
    }

    @Test func aCancelledCreateWhoseAnswerWasLostIsFoundAndDeleted() async {
        let classic = Classic([made, .success("{}")]), create = ClassicCloudCreate(.init(name: "box"))
        #expect(await create.undo(with: classic.vms, after: CloudAPIError.timedOut("x"), while: { true }))
        #expect(await classic.asked.map(\.verb) == ["create", "delete"])
    }

    @Test func aCancelledCreateThatCannotBeFoundSaysSo() async {
        let lost = CloudAPIError.timedOut("x")
        let classic = Classic([.failure(lost), .failure(lost)]), create = ClassicCloudCreate(.init(name: "box"))
        #expect(await !create.undo(with: classic.vms, after: lost, while: { true }))
        // Another account or team is active: nothing may be asked of it.
        let other = Classic([])
        #expect(await !create.undo(with: other.vms, after: lost, while: { false }))
        #expect(await other.asked.isEmpty)
        // Classic said no, so there is nothing to delete.
        #expect(await create.undo(with: other.vms, after: refused(402, "vm_limit_exceeded"), while: { true }))
    }
}
