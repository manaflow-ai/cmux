#if DEBUG
import Foundation

/// This tree's start has neither a quiet retry nor a reading by the Mac's name: what
/// ``DemoMacRefusals/start(answering:mac:)`` calls, as this tree's `startAppTab` does it (asked
/// once, read by `appTabStartResult(_:cwd:bound:)`), so MacRefusalCopyUITests runs here unchanged.
extension LiveWorkspaceCreationBackend {
    static let pendingPauses: [Duration] = []

    static func askedWhilePending(pauses: [Duration], sleep: (Duration) async throws -> Void,
                                  _ request: () async throws -> Data) async throws -> Data {
        try await request()
    }

    nonisolated static func appTabStartResult(_ reply: Data, cwd: String?, bound: String?, mac: String?) throws -> AppTabStartResult {
        try appTabStartResult(reply, cwd: cwd, bound: bound)
    }
}
#endif
