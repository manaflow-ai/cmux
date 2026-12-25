public import CmuxNextDaemon
import CmuxNextSettings
public import Foundation

/// DEV-only control methods for the lease-bound auth persistence proof.
public struct CaptureAuthControl: Sendable {
    public init() {}

    public func register(on router: ControlRouter?,
                         remote: @escaping @MainActor @Sendable (String, String, String, String) async -> CmuxNextDaemon.JSONValue,
                         cleanup: @escaping @MainActor @Sendable (_ prepare: Bool, _ leaseID: String?, _ bundleID: String?) async -> any Encodable & Sendable) {
        #if DEBUG || CMUX_BENCH_HOOKS
        router?.register([
            .async("debug.cloud.capture_prepare") { call in
                await run(call, prepare: true, cleanup: cleanup)
            },
            .async("debug.cloud.capture_cleanup") { call in
                await run(call, prepare: false, cleanup: cleanup)
            },
        ])
        router?.register(["prepare", "resume", "cleanup"].map { phase in
            .async("debug.remote.capture_" + phase) { call in
                guard call.params.count == 3,
                      let lease = call.params["lease_id"]?.stringValue,
                      let bundle = call.params["bundle_id"]?.stringValue,
                      let root = call.params["private_root"]?.stringValue else {
                    return .object(["ok": .bool(false), "code": .string("invalid_request"),
                                    "lease_bound": .bool(false), "worker_started": .bool(false),
                                    "identity_removed": .number(0), "relays_removed": .number(0),
                                    "verified_absent": .bool(false), "worker_quiescent": .bool(false),
                                    "worker_pid_exited": .bool(false), "descendants_exited": .bool(false)])
                }
                return remoteJSON(await remote(phase, lease, bundle, root))
            }.withDeadline(.fixed(.seconds(80)))
        })
        #endif
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    private func run(_ call: ControlCall, prepare: Bool,
                     cleanup: @escaping @MainActor @Sendable (_ prepare: Bool, _ leaseID: String?, _ bundleID: String?) async -> any Encodable & Sendable) async -> CmuxNextSettings.JSONValue {
        let result = await cleanup(prepare, call.params["lease_id"]?.stringValue, call.params["bundle_id"]?.stringValue)
        return json(result)
    }

    private func remoteJSON(_ result: CmuxNextDaemon.JSONValue) -> CmuxNextSettings.JSONValue {
        guard let data = try? JSONEncoder().encode(result),
              let value = try? JSONDecoder().decode(CmuxNextSettings.JSONValue.self, from: data) else { return .null }
        return value
    }

    private func json(_ result: any Encodable) -> CmuxNextSettings.JSONValue {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(result),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return .null }
        return CmuxNextSettings.JSONValue(foundation: object) ?? .null
    }
    #endif
}
