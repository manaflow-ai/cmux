public import CmuxNextAgentPane
public import CmuxNextDaemon
import Foundation

/// Why one of the startup check's daemon reads did not answer.
public nonisolated enum HomeChiefProbeError: Error, Sendable, Equatable {
    /// The daemon could not be reached (no daemon, or its socket refused); the text is the call's own.
    case unreachable(String)
    /// The read outlived its deadline.
    case timedOut(String)
    /// The daemon predates the call: no failure, Chief says what its brain runs on.
    case unsupported
    /// Any other refusal, in the daemon's words.
    case failed(String)
}

/// The startup check's two daemon reads as they answered: the harness health (`_acpmux/harness/health`) and the
/// model catalog (`_acpmux/models`), each with the error that stopped it. This is the boundary Meet Chief's failure
/// states are injected at: a DEV preview hands the check's rules the same values with a fault in them
/// (``HomeChiefOnboardingPreview``), so a previewed failure takes the path a real one does.
public nonisolated struct HomeChiefOnboardingProbe: Sendable {
    public var health: Result<[JSONValue], HomeChiefProbeError>
    public var catalog: Result<JSONValue, HomeChiefProbeError>

    public init(health: Result<[JSONValue], HomeChiefProbeError>, catalog: Result<JSONValue, HomeChiefProbeError>) {
        self.health = health
        self.catalog = catalog
    }

    /// No check to run (no local agent service by design, or a daemon from before the calls): nothing to fix.
    public static let unsupported = HomeChiefOnboardingProbe(health: .failure(.unsupported), catalog: .failure(.unsupported))
}

extension AcpmuxEnvironment {
    /// Meet Chief's startup check on this daemon: its harness health and its model catalog, each with the error that
    /// stopped it, so a check that cannot run says why in the chat. No Keychain prompt and no chat turn.
    /// - Parameter fresh: The daemon checks the harnesses again (the person may have signed in since); false reads
    ///   its last answer.
    public nonisolated func meetChiefProbe(fresh: Bool) async -> HomeChiefOnboardingProbe {
        func read(_ method: AcpmuxHarnessMethod, _ params: [String: any Sendable]) async -> Result<JSONValue, HomeChiefProbeError> {
            do {
                return .success(try JSONDecoder().decode(JSONValue.self, from: try await harness(method, params: params)))
            } catch let error as AcpmuxRPCError {
                if error.isMethodMissing { return .failure(.unsupported) }
                return .failure(error.isUnreachable ? .unreachable(error.message) : .failed(error.message))
            } catch {
                // The call's deadline is the agent pane's own error, which names itself in its description.
                let text = String(describing: error)
                return .failure(text.hasSuffix("missed its deadline") ? .timedOut(text) : .failed(text))
            }
        }
        // Both at once (a daemon that hangs costs one deadline, not two), and a fresh check asks each harness for
        // its models again: a model failure the person fixed goes away on Retry.
        async let healthRead = read(.health, fresh ? ["refresh": true] : [:])
        async let modelsRead = read(.models, fresh ? ["refresh": true] : [:])
        let (health, models) = await (healthRead, modelsRead)
        return HomeChiefOnboardingProbe(health: health.map { $0["harnesses"]?.arrayValue ?? [] }, catalog: models)
    }
}
