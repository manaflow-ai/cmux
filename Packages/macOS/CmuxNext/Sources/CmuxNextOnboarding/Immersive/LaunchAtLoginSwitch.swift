import CmuxNextWakeups
import Observation
import os
import ServiceManagement

/// The app's login item as setup's "open at login" switch shows it.
///
/// macOS answers for a login item through a service of its own, which may never return (``SystemServiceCall``). The
/// switch moves at once and macOS is asked off the main thread, one question at a time; the newest choice wins. When
/// macOS does not answer, the switch goes back: the choice was not taken.
@MainActor @Observable
final class LaunchAtLoginSwitch {
    /// The `SMAppService` calls, as a seam. Each may never return, so none runs on the main thread.
    nonisolated struct Service: Sendable {
        // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
        var isEnabled: @Sendable () -> Bool = { SMAppService.mainApp.status == .enabled }
        // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
        var register: @Sendable () throws -> Void = { try SMAppService.mainApp.register() }
        // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
        var unregister: @Sendable () throws -> Void = { try SMAppService.mainApp.unregister() }
    }

    private(set) var isOn = false
    /// What the login item is, as far as macOS said.
    @ObservationIgnored private var known = false
    @ObservationIgnored private var wanted: Bool?
    @ObservationIgnored private var reads = false
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private let service: Service
    @ObservationIgnored private let call: SystemServiceCall
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "onboarding.launchAtLogin")

    init(service: Service = Service(), limit: Duration = .seconds(5)) {
        self.service = service
        call = SystemServiceCall(owner: "onboarding.launchAtLoginCall", limit: limit)
    }

    /// Whether no question to macOS is out (tests wait for it).
    var isSettled: Bool { run == nil }

    /// Reads where the login item stands; a choice made meanwhile wins.
    func read() {
        reads = true
        start()
    }

    func toggle() {
        isOn.toggle()
        wanted = isOn
        start()
    }

    private func start() {
        guard run == nil else { return }
        // task-owner: `run`, one at a time; each question ends with macOS's answer or the call's limit
        run = Task {
            while await askNext() {}
            run = nil
        }
    }

    /// Asks the next question; false when none is left.
    private func askNext() async -> Bool {
        if reads {
            reads = false
            if let enabled = try? await call.ask(service.isEnabled) { known = enabled }
            if wanted == nil { isOn = known }
            return true
        }
        guard let on = wanted else { return false }
        wanted = nil
        do {
            if try await call.ask(on ? service.register : service.unregister) != nil {
                known = on
            } else {
                Self.logger.notice("macOS did not answer about opening cmux at login; the choice was not taken")
                if wanted == nil { isOn = known }
            }
        } catch {
            // Unsigned dev builds may refuse the registration; the walk still reflects the toggle.
        }
        return true
    }
}
