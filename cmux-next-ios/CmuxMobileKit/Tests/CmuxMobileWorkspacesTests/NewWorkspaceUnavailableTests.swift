#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// New Workspace's + takes its tap with no Mac to make a workspace on, and says why (Aziz,
/// 2026-12-09: the dimmed + let a tap through to the row under it). Each state says its own reason,
/// in the Mac's name; only what the phone physically can't do.
@MainActor struct NewWorkspaceUnavailableTests {
    func mac(online: Bool = true) -> MacDevice {
        var mac = AppStore.mock(tabMemory: .inMemory([:])).teams.flatMap(\.macs)[0]
        mac.isOnline = online
        return mac
    }

    @Test func eachStateSaysItsReason() {
        let resolve = NewWorkspaceBlock.resolve(mac:phoneOffline:live:connection:refusal:)
        let online = mac(), offline = mac(online: false)
        #expect(resolve(online, true, true, .connected, nil) == .phoneOffline)
        #expect(resolve(nil, false, true, nil, nil) == .noMac)
        #expect(resolve(offline, false, true, .connected, nil) == .offline)
        #expect(resolve(online, false, true, nil, nil) == .notConnected)
        #expect(resolve(online, false, true, .connecting, nil) == .reconnecting)
        #expect(resolve(online, false, true, .failed("timed out"), nil) == .reconnecting)
        #expect(resolve(online, false, true, .connected, .needsPairing) == .notApproved)
        #expect(resolve(online, false, true, .connected, .notAnswering) == .waitingForMac)
        #expect(resolve(online, false, true, .connected, nil) == .loading)
        // Sample data has no link.
        #expect(resolve(online, false, false, nil, nil) == .loading)
    }

    @Test func eachReasonIsItsOwnLineInTheMacsName() {
        let blocks: [NewWorkspaceBlock] = [.phoneOffline, .noMac, .offline, .notConnected, .reconnecting,
                                           .notApproved, .waitingForMac, .loading]
        let lines = blocks.map { NewWorkspaceFailure.text($0, macName: "Studio") }
        #expect(Set(lines).count == lines.count)
        for (block, line) in zip(blocks, lines) where block != .phoneOffline && block != .noMac {
            #expect(line.contains("Studio"), "\(block): \(line)")
        }
        #expect(NewWorkspaceFailure.text(.reconnecting, macName: "Studio") == "Not connected to Studio. Reconnecting…")
        #expect(NewWorkspaceFailure.text(.offline, macName: "Studio") == "Studio is offline. Open cmux on Studio to connect.")
    }
}
#endif
