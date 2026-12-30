import CmuxNextDaemonService
import Foundation
import Testing

/// A Cloud create's approval is one call (`integration.approval.approve`). A backend that does not know it gets
/// the three calls instead, each decided by Rust from the replies before it (cmux-cloud-start-core
/// `approval_answer`), so they go one after the other. A request that does not check out answers nothing.
@Suite(.timeLimit(.minutes(1))) struct CloudApprovalAnswerReadsTests {
    /// The person's session as an API Worker without the one call sees it: that op is `validation.invalid`.
    actor Wire {
        var ops: [String] = []
        var heldOp = "cloud.machine.create"

        func setHeldOp(_ op: String) { heldOp = op }

        func answer(_ body: Data) throws -> Data {
            let call = try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
            let op = call["op"] as? String ?? ""
            ops.append(op)
            let value: [String: Any]
            switch op {
            case "integration.approval.get":
                value = ["value": ["op": heldOp, "state": "pending", "params": ["name": "dev"], "digest": "dg_1"]]
            case "feed.list":
                value = ["value": ["items": [Self.item]]]
            case "feed.answer":
                value = ["ok": true]
            default:
                value = ["ok": false, "error": ["code": "validation.invalid"]]
            }
            return try JSONSerialization.data(withJSONObject: value)
        }

        private static var item: [String: Any] { [
            "id": "fi_1", "kind": "approve",
            "prompt": ["action": ["type": "tool", "tool": "cloud.machine.create",
                                  "input": ["approval": ["team": "team_a", "request": "apr_1", "digest": "dg_1"]]]],
            "poster": ["kind": "integration", "scope": "system:cloud:team_a"],
        ] }
    }

    private func approve(_ wire: Wire) async throws {
        let approvals = CloudApprovalAnswer(call: { _, body in try await wire.answer(body) })
        _ = try await approvals.approve(request: "apr_1", op: "cloud.machine.create",
                                        params: JSONSerialization.data(withJSONObject: ["name": "dev"]), team: "team_a")
    }

    @Test func aBackendWithoutTheOneCallGetsTheTwoReadsAndTheAnswer() async throws {
        let wire = Wire()
        try await approve(wire)
        #expect(await wire.ops == ["integration.approval.approve", "integration.approval.get", "feed.list", "feed.answer"])
    }

    @Test func aRequestForAnotherOpAnswersNothing() async throws {
        let wire = Wire()
        await wire.setHeldOp("cloud.machine.delete")
        await #expect(throws: CloudApprovalAnswer.Failure.mismatch(request: "apr_1", reason: "op")) { try await approve(wire) }
        #expect(await wire.ops == ["integration.approval.approve", "integration.approval.get"])
    }
}
