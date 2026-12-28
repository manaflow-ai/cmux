import CmuxNextCloud
import CmuxNextControl
import CmuxNextSettings
import CmuxNextCompat; import Foundation

// `vm.agent_key.create`: what `cmux vm token create` sends from inside cmux. The app holds
// the Stack session, so the CLI never sees it: the app asks the cmux VM API (vm.cmux.dev,
// workers/cmux-vm src/api/agents.ts) for an agent key and passes the answer through. An
// agent key holds only vm:read, vm:write and vm:exec, reaches only the VMs it creates, has
// a VM count and a USD/h budget, and expires within a day; revoking it or its expiry
// deletes its VMs. The CLI stores the key in the login Keychain and never prints it, so any
// process (a plain Terminal, Claude Desktop, a script) can then run `cmux vm run` without
// this socket. Behind Labs > Show Preview Features while the token flow is being shaped.
extension AppControl {
    func registerVMAgentKeyMethods(_ services: AppServices) {
        service?.router.register([
            ControlMethod.async("vm.agent_key.create") { call in
                let issuer = try await Self.vmIssuer(services)
                let planned = try Self.vmAgentKeyRequest(backend: issuer.backend, params: call.params)
                // A runtime selection names its own VM API; else the one Rust names for the backend.
                guard let baseURL = issuer.vmOrigin ?? URL(string: planned.baseUrl) else {
                    throw ControlError(code: "internal", message: "the cmux VM API address is invalid")
                }
                let answer = await Self.vmAgentKeyMint(issuer, baseURL: baseURL, body: planned.body)
                do { return try Self.vmAgentKeyAnswer(status: answer.status, body: answer.body, baseURL: baseURL, teamID: issuer.teamID) }
                catch let error as ControlError where answer.failure != nil { // no VM API answer: say why
                    throw ControlError(code: error.code, message: error.message, data: .object(["cause": .string(answer.failure ?? "")]))
                }
            }.withDeadline(.fixed(.seconds(25))),
        ])
    }

    struct VMIssuer: Sendable {
        var backend: CloudConfiguration.Backend
        /// The runtime selection's VM API, which wins over the backend's.
        var vmOrigin: URL?
        var teamID: String
        var accessToken: String
        var machineIO: CloudMachineIO? // the bundled cmux that runs `cmux cloud api`
    }

    /// The mint over cmux-cloud-api `vm.agent_key_create` (owner auth: the session and team): the VM API's status and body, or
    /// status 0 for no answer (Rust reads it as unreachable) with `failure` naming why, never a credential.
    nonisolated static func vmAgentKeyMint(_ issuer: VMIssuer, baseURL: URL, body: JSONValue, run: (@Sendable (Data, Duration) async throws -> Data)? = nil)
        async -> (status: Int, body: Data, failure: String?) {
        struct Reply: Decodable { var status: Int; var body: String }
        let (access, team) = (issuer.accessToken, issuer.teamID)
        let daemon = CloudDaemon.owner(baseURL: baseURL, credential: { access }, teamID: { team }, machineIO: issuer.machineIO, run: run)
        var (data, failure) = (Data(), String?.none) // returns only after the awaiting do (swiftlang/swift#92698)
        do { data = try await daemon.daemon("vm.agent_key_create", ["body_json": String(decoding: try JSONCoders.encode(body), as: UTF8.self)], timeout: .seconds(24)) }
        catch { failure = "cloud.vm.agent_key_create: \(error)" }
        guard failure == nil, let reply = try? JSONCoders.decode(Reply.self, from: data) else {
            return (0, Data(), failure ?? "cloud.vm.agent_key_create answered no {status, body}")
        }
        return (reply.status, Data(reply.body.utf8), nil)
    }

    /// The signed-in session and its team, behind the Cloud policy (not Labs, Leo 2026-10-30).
    nonisolated static func vmIssuer(_ services: AppServices) async throws -> VMIssuer {
        let (cloud, backend, vmOrigin, machineIO) = try await MainActor.run { () throws -> (CloudService, CloudConfiguration.Backend, URL?, CloudMachineIO?) in
            if let refusal = ControlError.policyRefusal("vm.agent_key.create", disabled: services.registry.disabledFeatures) { throw refusal }
            guard services.cloud.mayCallCloud else { throw ControlError(code: "cloud_disabled", message: Self.vmText(.cloudUnavailable)) }
            guard services.cloud.isSignedIn else { throw ControlError(code: "not_signed_in", message: Self.vmText(.notSignedIn)) }
            let configuration = services.cloud.configuration
            try configuration.buildSpace.check() // a misconfigured dev build refuses before any call
            return (services.cloud, configuration.backend, configuration.runtimeSelection?.vmOrigin, services.cloud.auth.machineIO)
        }
        guard let teamID = await MainActor.run(body: { cloud.auth.teamID }), !teamID.isEmpty else {
            throw ControlError(code: "no_team", message: Self.vmText(.noTeam))
        }
        guard let access = try? await cloud.auth.tokens().access else {
            throw ControlError(code: "not_signed_in", message: Self.vmText(.notSignedIn))
        }
        return VMIssuer(backend: backend, vmOrigin: vmOrigin, teamID: teamID, accessToken: access, machineIO: machineIO)
    }

    // The mint's rules are Rust's (cmux-cloud-config agent_key, the same ones `cmux vm token
    // create` links), asked over the app FFI's JSON channel: the body and its limits, the VM API
    // for the backend, and how the answer reads. cmux-cloud-api makes the call.

    nonisolated struct VMAgentKeyPlan: Decodable, Sendable {
        var baseUrl: String
        var body: JSONValue
    }

    nonisolated struct VMAgentKeyRefusal: Decodable, Sendable {
        var code: String
        var message: String
        var status: Int?
        var appText: String?
    }

    /// The request body and the VM API for `backend`, or the refusal of a bad limit.
    nonisolated static func vmAgentKeyRequest(backend: CloudConfiguration.Backend, params: [String: JSONValue]) throws -> VMAgentKeyPlan {
        struct Request: Encodable { var backend: [String: String]; var params: [String: JSONValue] }
        struct Reply: Decodable { var request: VMAgentKeyPlan?; var refusal: VMAgentKeyRefusal? }
        let wire: [String: String] = switch backend {
        case .production: ["kind": "production"]
        case let .development(url): ["kind": "development", "url": url.absoluteString]
        case let .localOnly(url): ["kind": "localOnly", "url": url.absoluteString]
        }
        let reply = CloudStartCore().call("cloud_vm_agent_key_request", Request(backend: wire, params: params), as: Reply.self)
        if let plan = reply?.request { return plan }
        throw reply?.refusal.map(vmAgentKeyError) ?? vmRulesUnavailable
    }

    /// The VM API's answer (`status` 0: none) as the socket's result: its fields plus `baseUrl`
    /// and `teamId`, so the CLI stores the key with the service and team it works at.
    nonisolated static func vmAgentKeyAnswer(status: Int, body: Data, baseURL: URL, teamID: String) throws -> JSONValue {
        struct Request: Encodable { var status: Int; var body: String; var baseUrl: String; var teamId: String }
        struct Reply: Decodable { var result: JSONValue?; var refusal: VMAgentKeyRefusal? }
        let request = Request(status: status, body: String(decoding: body, as: UTF8.self), baseUrl: baseURL.absoluteString, teamId: teamID)
        // A VM API answer is small; 64 KiB fits one without a retry.
        guard let data = try? JSONCoders.encode(request),
              let replyData = CloudStartCore().callData("cloud_vm_agent_key_answer", data, startingCapacity: 1 << 16),
              let reply = try? JSONCoders.decode(Reply.self, from: replyData)
        else { throw vmRulesUnavailable }
        if let result = reply.result { return result }
        throw reply.refusal.map(vmAgentKeyError) ?? vmRulesUnavailable
    }

    /// A refusal as this socket's error, in the app's own words where Rust names them. The key is never in it.
    nonisolated static func vmAgentKeyError(_ refusal: VMAgentKeyRefusal) -> ControlError {
        let message = switch refusal.appText {
        case "notSignedIn": Self.vmText(.notSignedIn)
        case "unreachable": Self.vmText(.unreachable)
        default: refusal.message
        }
        return ControlError(code: refusal.code, message: message, data: refusal.status.map { .object(["status": JSONValue($0)]) })
    }

    nonisolated static var vmRulesUnavailable: ControlError {
        ControlError(code: "internal", message: "the app's cmux VM rules did not answer")
    }

    enum VMText { case notSignedIn, noTeam, unreachable, cloudUnavailable }

    nonisolated static func vmText(_ text: VMText) -> String {
        switch text {
        case .notSignedIn:
            String(localized: "runs.error.notSignedIn", defaultValue: "Sign in to cmux first: run `cmux cloud sign-in`, or choose Sign In in the cmux app.", table: "Runs", bundle: .module.inAppLanguage)
        case .noTeam:
            String(localized: "vm.token.error.noTeam", defaultValue: "Choose a cmux team in the cmux app first.", table: "Runs", bundle: .module.inAppLanguage)
        case .unreachable:
            String(localized: "vm.token.error.unreachable", defaultValue: "The cmux VM service didn't answer. Try again in a moment.", table: "Runs", bundle: .module.inAppLanguage)
        case .cloudUnavailable:
            String(localized: "runs.error.cloudUnavailable", defaultValue: "cmux Cloud is not available for this account or team.", table: "Runs", bundle: .module.inAppLanguage)
        }
    }
}
