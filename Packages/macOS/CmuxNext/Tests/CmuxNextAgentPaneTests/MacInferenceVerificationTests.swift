import Foundation
import Testing
@testable import CmuxNextAgentLanes

@MainActor
@Suite
struct MacInferenceVerificationTests {
    private actor Platform {
        var requests: [String] = []
        var proofs: [[String: String]] = []
        var deviceCalls = 0
        var current = true
        let changesAccount: Bool
        let retention: String
        var attest: [(Int, String)]

        init(_ retention: String, changesAccount: Bool = false, attest: [(Int, String)] = []) {
            self.retention = retention
            self.changesAccount = changesAccount
            self.attest = attest
        }

        nonisolated var client: MacInferenceProof {
            MacInferenceProof(request: { try await self.call($0, $1) }, deviceToken: { await self.token() }, current: { await self.current })
        }

        func token() -> Data {
            deviceCalls += 1
            if changesAccount { current = false }
            return Data(repeating: UInt8(deviceCalls), count: 16)
        }

        func call(_ path: String, _ body: Data) throws -> (Int, Data) {
            requests.append(path)
            switch path {
            case "v1/inference/retention":
                #expect(body.isEmpty)
                return (200, Data(retention.utf8))
            case "v1/inference/device/challenge":
                #expect(body == Data("{}".utf8))
                let challenge = "challenge-in-test-\(requests.count)"
                let reply = #"{"challenge":"\#(challenge)","expires_at":4102444800000}"#
                return (200, Data(reply.utf8))
            case "v1/inference/device/attest":
                proofs.append(try JSONDecoder().decode([String: String].self, from: body))
                guard !attest.isEmpty else {
                    return (200, Data(#"{"verified":true,"hardware_blocked":false,"method":"devicecheck","app_id":null}"#.utf8))
                }
                let (status, text) = attest.removeFirst()
                return (status, Data(text.utf8))
            default:
                Issue.record("Unexpected route")
                throw URLError(.unsupportedURL)
            }
        }
    }

    private let retained = #"{"active":true,"hardware_attestation_required":true}"#
    private let trial = #"{"active":false,"hardware_attestation_required":true,"zdr_trial":{"remaining":1}}"#

    @Test func newAccountAndStatusOnlyReadsNeverTriggerDeviceCheck() async {
        for config in [retained, trial] {
            let server = Platform(config)
            #expect(await server.client.run(verify: false) == .ready)
            #expect(await server.requests == ["v1/inference/retention"])
            #expect(await server.deviceCalls == 0)
        }
        for config in [
            #"{"active":true}"#,
            #"{"active":true,"hardware_attestation_required":false}"#,
            #"{"active":false,"hardware_attestation_required":true,"zdr_trial":{"remaining":0}}"#,
            #"{"active":false,"hardware_attestation_required":true}"#,
            #"{"active":true,"hardware_verified":true}"#,
            #"{"active":true,"hardware_attestation_required":"true"}"#,
            #"{"hardware_attestation_required":true,"zdr_trial":{"remaining":1}}"#,
            "invalid",
        ] {
            let server = Platform(config)
            _ = await server.client.run(verify: true)
            #expect(await server.requests == ["v1/inference/retention"])
            #expect(await server.deviceCalls == 0)
        }
    }

    @Test func bothConsentedUseAndAnUnspentZDRTrialCanAnswerTheChallenge() async {
        for config in [retained, trial] {
            let server = Platform(config)
            #expect(await server.client.run(verify: true) == .verified)
            #expect(await server.deviceCalls == 1)
            #expect(await server.requests == ["v1/inference/retention", "v1/inference/device/challenge", "v1/inference/device/attest"])
            let expected = ["challenge": "challenge-in-test-2", "device_token": Data(repeating: 1, count: 16).base64EncodedString()]
            #expect(await server.proofs == [expected])
        }
    }

    @Test func aChangeOfAccountWhileAppleAnswersNeverSendsTheProof() async {
        let server = Platform(trial, changesAccount: true)
        #expect(await server.client.run(verify: true) == .unavailable)
        #expect(await server.deviceCalls == 1)
        #expect(await server.proofs.isEmpty)
    }

    @Test func onlyAnExpiredChallengeGetsOneFreshAttempt() async {
        let expired = (403, #"{"error":{"code":"inference.device.challenge"}}"#)
        let server = Platform(retained, attest: [expired])
        #expect(await server.client.run(verify: true) == .verified)
        let proofs = await server.proofs
        #expect(proofs.map { $0["challenge"] } == ["challenge-in-test-2", "challenge-in-test-4"])
        #expect(proofs.first?["device_token"] != proofs.last?["device_token"])
        let twice = Platform(retained, attest: [expired, expired])
        #expect(await twice.client.run(verify: true) == .unavailable)
        #expect(await twice.deviceCalls == 2)
        for answer in [
            (401, #"{"error":{"code":"auth.required"}}"#),
            (403, #"{"error":{"code":"inference.device.blocked"}}"#),
            (200, #"{"verified":true,"hardware_blocked":true,"method":"devicecheck"}"#),
            (200, #"{"verified":false,"hardware_blocked":false,"method":"devicecheck"}"#),
            (200, #"{"verified":true}"#),
            (200, "malformed"),
        ] {
            let failed = Platform(retained, attest: [answer])
            #expect(await failed.client.run(verify: true) == .unavailable)
            #expect(await failed.deviceCalls == 1)
        }
    }

    @Test func anIntroductionIsSharedButVerificationAlwaysReadsCurrentEligibility() async {
        let check = MacInferenceVerification()
        let server = Platform(trial)
        let account = ["user", "team"]
        for _ in 0..<2 {
            _ = await check.run(account: account, verify: false) { await server.client.run(verify: false) }
        }
        #expect(await server.requests.count == 1)
        #expect(await check.run(account: account, verify: true) { await server.client.run(verify: true) })
        #expect(await server.requests.count == 4)
        check.cancel()
        _ = await check.run(account: account, verify: false) { await server.client.run(verify: false) }
        #expect(await server.requests.count == 5)
    }

    @Test func cancellationDoesNotLetALateVerificationIntroduceTheNextAccount() async {
        let check = MacInferenceVerification()
        let (started, signal) = AsyncStream.makeStream(of: Bool.self)
        let (hold, release) = AsyncStream.makeStream(of: Bool.self)
        // task-owner: always joined below after the account change releases the held response.
        let pending = Task {
            await check.run(account: ["first", nil], verify: true) {
                signal.yield(true)
                signal.finish()
                for await _ in hold { break }
                return .verified
            }
        }
        for await _ in started { break }
        check.cancel()
        release.finish()
        #expect(await pending.value == false)
        let next = Platform(trial)
        _ = await check.run(account: ["second", nil], verify: false) { await next.client.run(verify: false) }
        #expect(await next.requests == ["v1/inference/retention"])
    }
}
