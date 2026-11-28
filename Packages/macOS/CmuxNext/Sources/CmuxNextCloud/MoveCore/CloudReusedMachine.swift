import Foundation

/// The person's own machine a Cloud start reused on its own (they picked none) did not connect in time: the start leaves
/// that machine as it is, never stopping or deleting it, says so on its card, and goes to a new machine (the plan's `skip`).
public struct CloudReusedMachineStuck: Error {
    public let machine: String, title: String, cause: any Error
    public init(machine: String, title: String, cause: any Error) { (self.machine, self.title, self.cause) = (machine, title, cause) }
}

public enum CloudReusedMachine {
    /// How long a reused machine has to come up before the start goes to a new one: the wait and the new machine together
    /// stay inside the 180 s a start's machine had alone plus a new machine's own boot.
    public static let connectWait: Duration = .seconds(60)

    /// `attempt` with `skip`; each reused machine that does not connect is skipped (`replaced` says so) on the next attempt, once each.
    public static func run<T>(skip: [String] = [], isolation: isolated (any Actor)? = #isolation, attempt: ([String]) async throws -> T,
                              replaced: (CloudReusedMachineStuck) -> Void) async throws -> T {
        do { return try await attempt(skip) } catch let stuck as CloudReusedMachineStuck {
            guard !Task.isCancelled, !skip.contains(stuck.machine) else { throw stuck.cause }
            replaced(stuck)
            return try await run(skip: skip + [stuck.machine], attempt: attempt, replaced: replaced)
        }
    }
}
