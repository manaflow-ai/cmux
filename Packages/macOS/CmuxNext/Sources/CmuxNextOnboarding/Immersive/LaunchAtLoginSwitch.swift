import Observation
import ServiceManagement

/// The app's login item as setup's "open at login" switch shows it.
@MainActor @Observable
final class LaunchAtLoginSwitch {
    /// The `SMAppService` calls, as a seam.
    nonisolated struct Service: Sendable {
        var isEnabled: @Sendable () -> Bool = { SMAppService.mainApp.status == .enabled }
        var register: @Sendable () throws -> Void = { try SMAppService.mainApp.register() }
        var unregister: @Sendable () throws -> Void = { try SMAppService.mainApp.unregister() }
    }

    private(set) var isOn = false
    @ObservationIgnored private let service: Service
    @ObservationIgnored private var toggled = false

    init(service: Service = Service(), limit: Duration = .seconds(5)) {
        self.service = service
    }

    func read() {
        // task-owner: one background read of the login item status; ends with the read.
        Task { [service] in
            let enabled = await Task.detached(priority: .utility) { service.isEnabled() }.value
            if !toggled { isOn = enabled }
        }
    }

    func toggle() {
        toggled = true
        isOn.toggle()
        // Unsigned dev builds may refuse the registration; the walk still reflects the toggle.
        if isOn { try? service.register() } else { try? service.unregister() }
    }
}
