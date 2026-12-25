import CmuxNextWakeups
public import ServiceManagement

/// One launchd job the app registers with `SMAppService`: the server's agent or its privileged helper.
///
/// macOS answers for these jobs through a service of its own, which never returns while it is stuck. Each question
/// runs off the main thread with a limit (``SystemServiceCall``); no answer is ``Failure/noAnswer``, so a person
/// reads what to do instead of waiting without an end.
public nonisolated struct ServerJob: Sendable {
    public enum Failure: Error, Equatable {
        /// The user must allow the job in System Settings > Login Items.
        case requiresApproval
        /// macOS did not answer in time. What was asked for may still happen later.
        case noAnswer
        case failed(String)
    }

    /// The `SMAppService` calls, as a seam. Each may never return, so none runs on the main thread.
    public struct Service: Sendable {
        var status: @Sendable () -> SMAppService.Status
        var register: @Sendable () throws -> Void
        var unregister: @Sendable () throws -> Void

        public init(status: @escaping @Sendable () -> SMAppService.Status, register: @escaping @Sendable () throws -> Void,
                    unregister: @escaping @Sendable () throws -> Void) {
            self.status = status
            self.register = register
            self.unregister = unregister
        }
    }

    private let service: Service
    private let openLoginItems: @MainActor @Sendable () -> Void
    private let call: SystemServiceCall

    public init(service: Service, openLoginItems: @escaping @MainActor @Sendable () -> Void = { SMAppService.openSystemSettingsLoginItems() },
                limit: Duration = .seconds(10)) {
        self.service = service
        self.openLoginItems = openLoginItems
        call = SystemServiceCall(owner: "server.jobCall", limit: limit)
    }

    /// A LaunchAgent the app bundle carries.
    public static func agent(plistName: String) -> ServerJob {
        ServerJob(service: Service(
            // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
            status: { SMAppService.agent(plistName: plistName).status },
            // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
            register: { try SMAppService.agent(plistName: plistName).register() },
            // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
            unregister: { try SMAppService.agent(plistName: plistName).unregister() }))
    }

    /// A LaunchDaemon the app bundle carries.
    public static func daemon(plistName: String) -> ServerJob {
        ServerJob(service: Service(
            // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
            status: { SMAppService.daemon(plistName: plistName).status },
            // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
            register: { try SMAppService.daemon(plistName: plistName).register() },
            // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
            unregister: { try SMAppService.daemon(plistName: plistName).unregister() }))
    }

    public func status() async throws(Failure) -> SMAppService.Status {
        try await ask(service.status)
    }

    /// Registers the job. Idempotent: an enabled job stays enabled. Call it from an explicit user action only: it
    /// may open System Settings.
    public func register() async throws(Failure) {
        switch try await status() {
        case .enabled:
            return
        case .requiresApproval:
            await openLoginItems()
            throw .requiresApproval
        default:
            try await ask(service.register)
            guard try await status() == .requiresApproval else { return }
            await openLoginItems()
            throw .requiresApproval
        }
    }

    /// Unregisters the job; one that is not registered is skipped.
    public func unregister() async throws(Failure) {
        guard try await status() != .notRegistered else { return }
        try await ask(service.unregister)
    }

    private func ask<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws(Failure) -> T {
        let answer: T?
        do { answer = try await call.ask(body) } catch { throw .failed(String(describing: error)) }
        guard let answer else { throw .noAnswer }
        return answer
    }
}
