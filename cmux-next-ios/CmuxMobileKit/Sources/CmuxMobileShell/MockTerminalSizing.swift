#if DEBUG
import CmuxMobileModel

/// DEBUG mock mode's Macs' terminal sizing policies, in memory: mock mode has
/// no link, so without it Settings → Terminal Size When Shared → a Mac could
/// only say it is not connected, and captures never showed the page's picker.
@MainActor final class MockTerminalSizing: TerminalSizingService {
    static let shared = MockTerminalSizing()
    private var policies: [String: HostSizePolicy] = [:]

    var thisDeviceID: String? { "mock-iphone" }

    func hostPolicy(macID: String, surface: Int?) async throws -> HostSizePolicyInfo {
        HostSizePolicyInfo(policy: policies[macID] ?? HostSizePolicy())
    }

    func setHostPolicy(macID: String, policy: HostSizePolicy) async throws -> HostSizePolicy {
        policies[macID] = policy
        return policy
    }
}
#endif
