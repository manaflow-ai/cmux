#if os(iOS)
import CmuxMobileModel
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "workspaces")

/// The compose button's (+) takes its own tap in every state (Aziz, 2026-12-09: "Our bottom right +
/// button in iOS app doesnt accept clicks (clicks go to the workspace row underneath it) when
/// everything is dimmed (e.g. app is Updating)"). While no Mac can take a new workspace it stays
/// dimmed, and a tap on it says why in the app's toast, as the tab strip's (+) does: only what the
/// phone physically can't do (no network, no link, the Mac offline or not answering), never a
/// phone-only rule.
extension WorkspacesList {
    /// A tap on (+) while no Mac can take a workspace (`WorkspaceComposeButton.target` is nil).
    func newWorkspaceUnavailable() {
        let mac = unavailableMac
        var connection = mac.flatMap { store.macConnection[$0.id] }
        // A Mac the link left idle is dialed now, as a tap on its row would: the toast says so.
        if let mac, mac.isOnline, store.tracksMacData, connection == nil, let linking, linking.canLink(mac.id) {
            linking.link(mac.id)
            connection = .connecting
        }
        let block = NewWorkspaceBlock.resolve(mac: mac, phoneOffline: store.isOffline, live: store.tracksMacData,
                                              connection: connection, refusal: mac.flatMap { store.workspacesRefusalNow($0.id) })
        log.info("new workspace tapped with no Mac to take it: \(String(describing: block), privacy: .public)")
        creator.onNewWorkspaceUnavailable?(NewWorkspaceFailure.text(block, macName: mac.map(displayName) ?? ""))
    }

    /// The Mac a tap would have made the workspace on: the filtered Mac, else the preferred one,
    /// else the first online Mac, else the first listed one; nil with no Mac at all.
    var unavailableMac: MacDevice? {
        if let id = scope.macID, let mac = macs.first(where: { $0.id == id }) { return mac }
        let preferred = macs.first { $0.id == creator.preferredMacID }
        if let preferred, preferred.isOnline { return preferred }
        return macs.first(where: \.isOnline) ?? preferred ?? macs.first
    }
}

/// Why no new workspace can be made now, in the order a person can do something about it.
enum NewWorkspaceBlock: Equatable, Sendable {
    /// This iPhone has no network.
    case phoneOffline
    /// No Mac is listed on the team.
    case noMac
    /// The Mac's presence says it is offline.
    case offline
    /// No link to the Mac and nothing dialing it.
    case notConnected
    /// The link to the Mac is being dialed or redialed.
    case reconnecting
    /// The link is up but the Mac has not approved this iPhone.
    case notApproved
    /// The link is up but cmux on the Mac is not answering for its list yet.
    case waitingForMac
    /// The link is up and the Mac's list is still being read.
    case loading

    static func resolve(mac: MacDevice?, phoneOffline: Bool, live: Bool, connection: MacConnection?,
                        refusal: MacWorkspacesRefusal?) -> NewWorkspaceBlock {
        if phoneOffline { return .phoneOffline }
        guard let mac else { return .noMac }
        guard mac.isOnline else { return .offline }
        // Sample data has no link: a Mac there that takes nothing is still loading.
        guard live else { return .loading }
        switch connection {
        case nil: return .notConnected
        case .connecting, .failed: return .reconnecting
        case .connected:
            switch refusal {
            case .needsPairing: return .notApproved
            case .notAnswering: return .waitingForMac
            case nil: return .loading
            }
        }
    }

}

/// The words for a New Workspace tap that made nothing: the answer to what the person just did, never a
/// state shown on its own. What is wrong, then what happens next or what to do, in the Mac's name.
enum NewWorkspaceFailure {
    static func text(_ block: NewWorkspaceBlock, macName: String) -> String {
        switch block {
        case .phoneOffline:
            String(localized: "mobile.workspaces.new.refusal.phoneOffline",
                   defaultValue: "This iPhone is offline. New workspaces open once it's back online.", bundle: .module)
        case .noMac:
            String(localized: "mobile.workspaces.new.refusal.noMac",
                   defaultValue: "No Mac to make a workspace on. Open cmux on your Mac to connect it.", bundle: .module)
        case .offline:
            String(localized: "mobile.workspaces.new.refusal.offline",
                   defaultValue: "\(macName) is offline. Open cmux on \(macName) to connect.", bundle: .module)
        case .notConnected:
            String(localized: "mobile.workspaces.new.refusal.notConnected",
                   defaultValue: "Not connected to \(macName). Open cmux on \(macName) to connect.", bundle: .module)
        case .reconnecting:
            String(localized: "mobile.workspaces.new.refusal.reconnecting",
                   defaultValue: "Not connected to \(macName). Reconnecting…", bundle: .module)
        case .notApproved:
            String(localized: "mobile.workspaces.new.refusal.notApproved",
                   defaultValue: "\(macName) hasn't approved this iPhone. Allow it on \(macName) to make workspaces.", bundle: .module)
        case .waitingForMac:
            String(localized: "mobile.workspaces.new.refusal.waitingForMac",
                   defaultValue: "Waiting for cmux on \(macName). New workspaces open once it answers.", bundle: .module)
        case .loading:
            String(localized: "mobile.workspaces.new.refusal.loading",
                   defaultValue: "\(macName) is still loading its workspaces. New workspaces open once they're loaded.", bundle: .module)
        }
    }
}
#endif
