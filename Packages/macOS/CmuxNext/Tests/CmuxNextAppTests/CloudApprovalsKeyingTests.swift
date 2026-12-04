import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemonService
import CommonCrypto
import Foundation
import Testing

/// cmux#73990: a Cloud start keys the running daemon in one call (the keyed start answers person_holds in its own
/// exec), checks that proof against its own key, and never asks a second call; a machine that takes a key only by a
/// restart, or an older service, falls back to the old path; any other refusal is the answer.
@MainActor
struct CloudApprovalsKeyingTests {
    /// The key line `write` sends, as the machine's daemon would read it from stdin.
    private static func keyHex(_ write: (OutputStream) -> Bool) -> String {
        let stream = OutputStream.toMemory()
        stream.open()
        _ = write(stream)
        stream.close()
        let data = stream.property(forKey: .dataWrittenToMemoryStreamKey) as? Data ?? Data()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The daemon's person_holds answer (acpmux hub/person.rs): HMAC-SHA256(key, "acpmux-person-holds-v1\0instance\0nonce").
    private static func proof(keyHex: String, instance: String, nonce: String) -> String {
        var key = [UInt8](), index = keyHex.startIndex
        while index < keyHex.endIndex {
            let next = keyHex.index(index, offsetBy: 2)
            key.append(UInt8(keyHex[index..<next], radix: 16) ?? 0)
            index = next
        }
        var message = Array("acpmux-person-holds-v1".utf8)
        for part in [instance, nonce] { message.append(0); message.append(contentsOf: part.utf8) }
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), key, key.count, message, message.count, &out)
        return out.map { String(format: "%02x", $0) }.joined()
    }

    private static func route(holdsAsked: @escaping () -> Void, enroll: @escaping (_ keyHex: String, _ nonce: String) throws -> CloudOwnerAPIClient.KeyedStart) -> CloudApprovalsKeying.Route {
        CloudApprovalsKeying.Route(
            keyedStart: { _, _, _ in Issue.record("an enroll never runs the restart start"); return "never" },
            personHolds: { _, _ in holdsAsked(); return (instance: "other", proof: "") },
            failure: { _ in .keyNotHeld },
            enroll: { _, length, nonce, write in
                let hex = keyHex(write)
                #expect(hex.count + 1 == length, "the key line's length is the key_length the service reads")
                return try enroll(hex, nonce)
            }
        )
    }

    @Test func theKeyedStartsOwnProofBindsTheKeyWithNoSecondCall() async {
        let machine = "cloud-keying-one-call-\(UUID().uuidString)"
        var holdsAsked = 0
        let route = Self.route(holdsAsked: { holdsAsked += 1 }) { hex, nonce in
            .init(instance: "run-1", holds: .init(instance: "run-1", proof: Self.proof(keyHex: hex, instance: "run-1", nonce: nonce)))
        }
        #expect(await CloudApprovalsKeying.enroll(machine: machine, route: route, stillCurrent: { true }) == true)
        #expect(holdsAsked == 0, "the proof came in the keyed start's own answer")
        #expect(AcpmuxRemotePersonKeys.shared.instance(machine: machine) == "run-1")
        AcpmuxRemotePersonKeys.shared.drop(machine: machine)
    }

    @Test func aWrongProofIsRefusedAndNeverAskedAgain() async {
        let machine = "cloud-keying-wrong-proof-\(UUID().uuidString)"
        var holdsAsked = 0
        let route = Self.route(holdsAsked: { holdsAsked += 1 }) { _, _ in
            .init(instance: "run-1", holds: .init(instance: "run-1", proof: String(repeating: "0", count: 64)))
        }
        #expect(await CloudApprovalsKeying.enroll(machine: machine, route: route, stillCurrent: { true }) == false)
        #expect(holdsAsked == 0)
        #expect(AcpmuxRemotePersonKeys.shared.instance(machine: machine) == nil, "no key is bound on a wrong proof")
    }

    @Test func aRestartOnlyMachineOrAnOlderServiceFallsBackAndOtherRefusalsAreTheAnswer() async {
        let machine = "cloud-keying-fallback-\(UUID().uuidString)"
        let needsRestart = CloudAPIError.http(status: 409, code: "cloud.acpmux.needs_restart", message: "", action: nil, traceId: nil)
        let olderService = CloudAPIError.http(status: 400, code: "validation.invalid", message: "", action: nil, traceId: nil)
        let busy = CloudAPIError.http(status: 409, code: "cloud.acpmux.busy", message: "", action: nil, traceId: nil)
        let cases: [(CloudAPIError, Bool?)] = [(needsRestart, nil), (olderService, nil), (busy, false)]
        for (error, answer) in cases {
            let route = Self.route(holdsAsked: {}) { _, _ in throw error }
            #expect(await CloudApprovalsKeying.enroll(machine: machine, route: route, stillCurrent: { true }) == answer)
        }
        let none = CloudApprovalsKeying.Route(keyedStart: { _, _, _ in "" }, personHolds: { _, _ in ("", "") }, failure: { _ in .keyNotHeld })
        #expect(await CloudApprovalsKeying.enroll(machine: machine, route: none, stillCurrent: { true }) == nil, "a route with no enroll goes on as before")
    }
}
