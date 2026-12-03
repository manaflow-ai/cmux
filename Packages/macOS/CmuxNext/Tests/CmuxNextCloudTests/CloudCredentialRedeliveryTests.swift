@testable import CmuxNextCloud
import Foundation
import Testing

/// An open Cloud chat's credential sent again (``CloudAgentCredentials/restoreBinding(_:chat:machine:sessionID:harness:model:replace:onDelivered:onRefusal:)``,
/// ``CloudAgentCredentials/resend(machine:)``) when its machine comes back from a pause or its pane reattaches.
@MainActor
@Suite
struct CloudCredentialRedeliveryTests {
    /// One machine session's received pushes.
    final class Machine: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [[String: String]] = []
        var pushes: [[String: String]] { lock.withLock { got } }
        func push(_ env: [String: String]) -> CloudAgentCredentialRefresher.PushOutcome { lock.withLock { got.append(env); return .delivered } }
    }

    private func keyReply(kind: String, instance: String, key: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["family": "claude", "kind": kind, "credential_instance": instance, "env": ["ANTHROPIC_API_KEY": key]])
    }

    /// cmux#66354: an idle Cloud chat whose machine paused and came back (a new link), or whose pane reattached, read its
    /// credential again from this Mac's acpmux. A read it did not answer for a moment showed "The connection is temporarily
    /// unavailable. [Settings]" over the composer and stayed. A read that is unavailable is read again within the bound and
    /// delivers; one still unavailable shows no notice and is read again by the next link; a refusal still notifies.
    @Test func anUnavailableReadOnAResumedMachinesLinkRetriesWithoutANotice() async throws {
        let instance = UUID().uuidString
        var failing = 2, reads = 0, refusal: CloudAgentCredentials.Failure?
        let credentials = CloudAgentCredentials(machineIdentity: "mac") { id in
            reads += 1
            if failing > 0 { failing -= 1; throw CloudAgentCredentials.Failure.unavailable(connection: id) }
            if failing < 0 { throw CloudAgentCredentials.Failure.refused(reason: "connections.disabled") }
            return try keyReply(kind: "api-key", instance: instance, key: "fixture-\(reads)")
        }
        credentials.readCredentialConnections = {
            .init(connections: [.init(id: "anthropic-key", families: ["claude"], credentialInstance: instance)])
        }
        failing = 0
        let binding = try #require(credentials.credentialBinding(try await credentials.credential(forConnection: "anthropic-key")))
        let machine = Machine()
        var delivered = 0
        failing = 2
        await credentials.restoreBinding(binding, chat: "1+1", machine: "m1", sessionID: "session", harness: "claude", model: nil,
                                         replace: { machine.push($0?.env ?? [:]) }, onDelivered: { delivered += 1 },
                                         onRefusal: { refusal = $0 })
        #expect(refusal == nil && delivered == 1 && machine.pushes.count == 1, "two unavailable reads, then delivered")

        failing = .max
        #expect(credentials.linked(machine: "m1", handshake: "resumed"))
        #expect(await credentials.resend(machine: "m1") == 0)
        #expect(refusal == nil && machine.pushes.count == 1, "still unavailable: no notice, nothing sent")

        failing = 0
        #expect(credentials.linked(machine: "m1", handshake: "resumed-again"))
        #expect(await credentials.resend(machine: "m1") == 1)
        #expect(refusal == nil && delivered == 2 && machine.pushes.count == 2, "the next link delivers it")

        failing = -1
        #expect(credentials.linked(machine: "m1", handshake: "refused-read"))
        _ = await credentials.resend(machine: "m1")
        #expect(refusal == .refused(reason: "connections.disabled"), "a refusal still shows its notice")
    }
}
