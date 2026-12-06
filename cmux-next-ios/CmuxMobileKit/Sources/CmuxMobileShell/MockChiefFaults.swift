#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileFeed
import CmuxMobileModel
import Foundation

/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report
/// (cmuxterm-hq `reports/ios-states`, `InActionChiefCaptureUITests`). File-private: other modules keep their own.
private enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }
}

/// The mock account's Home and Chief under the report's faults: what the mock Mac's link and list
/// would be, set on the same store and feed the live coordinator writes (as the `retry-home-*`
/// demos do), at launch and before any tap. Nothing without `CMUX_MOBILE_FAULTS`.
/// - `home.kept=N`: N rows of the Mac's list kept from an earlier read (0: an empty list);
/// - `home.link=connecting|connected|unreachable|offline[:quit|sleep|connections_off|signed_out]`:
///   this phone's link to the Mac, or the Mac's presence;
/// - `home.list=hang|fail`: the Mac's list never comes, or its read failed (link up);
/// - `home.updating=on`: the kept rows show while the Mac's list is on its way (it never comes);
/// - `chief.mac=on`: the Mac Chief names its Mac ("Waiting for Aziz's Mac Studio…");
/// - `cloud.service=mock`: the account's Cloud Chiefs from the mock Cloud service (needs `cloud.gate=on`);
/// - `cloud.computer=paused|starting|running`: Chief's Cloud computer in that state (``MockChiefComputer``);
/// - `chief.account=on`: the account owns its Chiefs (the voice note sends for it);
/// - `chief.reconnect=on`: the Mac Chief can be opened again (Try Again), as the coordinator sets it.
@MainActor
enum MockChiefFaults {
    static let macID = "mac-studio"

    static func runIfConfigured(shell: ShellModel) {
        guard ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"]?.isEmpty == false else { return }
        let store = shell.store
        let feed = MacHomeFeed.shared
        if let kept = MockFaults.mode("home.kept").flatMap(Int.init) {
            if MockFaults.mode("home.updating") != nil {
                feed.seedKeptRowsForDemo(count: kept, macID: macID)
            } else {
                feed.seedStressRows(count: kept, macID: macID)
            }
        }
        if let link = MockFaults.mode("home.link") {
            store.tracksMacData = true
            switch link {
            case "connecting": store.macConnection[macID] = .connecting
            case "connected": store.macConnection[macID] = .connected
            case "unreachable": store.macConnection[macID] = .failed("Can't reach the Mac right now.")
            default:
                // `offline[:reason]`: the Mac's presence says offline; an offline Mac is never dialed.
                let reason = link.split(separator: ":").dropFirst().first.flatMap { MacOfflineReason(rawValue: String($0)) }
                store.teams = store.teams.map { team in
                    var team = team
                    team.macs = team.macs.map { mac in
                        var mac = mac
                        if mac.id == macID {
                            mac.isOnline = false
                            mac.offlineReason = reason
                            mac.lastSeenAt = Date().addingTimeInterval(-25 * 60)
                        }
                        return mac
                    }
                    return team
                }
                store.macConnection[macID] = nil
            }
            // A Mac with no rows read yet: its list is on its way (nothing kept).
            feed.showKeptRows(of: macID)
        }
        switch MockFaults.mode("home.list") {
        case "hang"?:
            store.tracksMacData = true
            if store.macConnection[macID] == nil { store.macConnection[macID] = .connected }
            feed.showKeptRows(of: macID)
        case "fail"?:
            store.tracksMacData = true
            if store.macConnection[macID] == nil { store.macConnection[macID] = .connected }
            feed.showKeptRows(of: macID)
            feed.setProblemForDemo("Can't reach the Mac right now.")
        default: break
        }
        MockFeedFaults.applyIfConfigured()
        // `cloud.service=mock` (with `cloud.gate=on`): the account's Cloud Chiefs, read from the mock Cloud
        // service (MockCloudService in CmuxMobileChief), as a signed-in account's coordinator starts them.
        if MockFaults.mode("cloud.service") == "mock", ChiefSources.shared.activeUserID == nil,
           let base = URL(string: "https://cloud.mock.invalid") {
            ChiefSources.shared.start(userID: shell.auth.user?.id ?? "mock", config: ChiefCloudConfig(baseURL: base)) { _ in "mock" }
        }
        // `chief.account=on`: the mock account owns its Chiefs (as a signed-in account's coordinator
        // starts them), so the Action Button's voice note has an account to send for.
        if MockFaults.mode("chief.account") != nil, ChiefSources.shared.activeUserID == nil {
            ChiefSources.shared.start(userID: shell.auth.user?.id ?? "mock", config: nil) { _ in "mock" }
        }
        let chief = ChiefSources.shared.mac
        if MockFaults.mode("chief.mac") != nil {
            chief.macName = store.teams.flatMap(\.macs).first { $0.id == macID }?.name
        }
        if MockFaults.mode("chief.reconnect") != nil {
            chief.reconnect = { [weak chief] in chief?.use(ChiefMockBackend()) }
        }
    }
}

/// Chief's Cloud computer as a Mac's Cloud directory would list it (`cloud.computer=STATUS`): one machine
/// that ran, in that status, on the mock Mac, which streams no desktop. Installed by the shell's mock mode.
@MainActor
final class MockChiefComputer: ChiefComputerSource {
    static let shared = MockChiefComputer()

    static func installIfConfigured() {
        guard MockFaults.mode("cloud.computer") != nil else { return }
        ChiefComputer.shared.source = shared
    }

    func computerMac(preferring preferred: String?) -> ChiefComputerMac? {
        guard CloudGate.enabled else { return nil }
        return ChiefComputerMac(macID: MockChiefFaults.macID, streamsDesktop: false)
    }

    func computerDirectory(on macID: String) async throws -> ChiefComputerDirectory {
        try await Task.sleep(for: .milliseconds(400))
        let status = MockFaults.mode("cloud.computer") ?? "paused"
        return ChiefComputerDirectory(paid: true, desktops: true, machines: [
            .init(machineID: "vm_mock_build", teamID: "team_mock", name: "Build Box", status: status, ran: true),
        ])
    }
}
#endif
