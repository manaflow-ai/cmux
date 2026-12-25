#if canImport(UIKit)
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileShare
import Foundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "share")

/// The Share extension's list of destinations (``ShareSnapshot``), written into the App Group each
/// time the app goes to the background: the extension is used from another app, so the list it
/// shows is what the app last knew. Chief, then every agent and terminal tab of the active team's
/// workspaces, the most recently active first.
@MainActor
enum ShareSnapshots {
    /// Workspaces listed, most recently active first.
    static let maxWorkspaces = 80
    /// Destinations listed in all.
    static let maxDestinations = 240

    static func make(store: AppStore, signedIn: Bool, userID: String?, chiefMacID: String?, chiefAvatar: String? = nil,
                     look: ShareSnapshot.Look? = nil, now: Date = Date()) -> ShareSnapshot {
        guard signedIn else { return ShareSnapshot(account: .signedOut, userID: nil, macs: [], destinations: [], writtenAt: now) }
        let macs = store.activeTeam?.macs ?? []
        guard !macs.isEmpty else { return ShareSnapshot(account: .noMac, userID: userID, macs: [], destinations: [], writtenAt: now) }
        let names = Dictionary(macs.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var destinations = [ShareDestination.chief(macID: chiefMacID, macName: chiefMacID.flatMap { names[$0] }, avatar: chiefAvatar)]
        let workspaces = store.activeWorkspaces
            .filter { !$0.isArchived }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
            .prefix(maxWorkspaces)
        for workspace in workspaces {
            // The Workspaces list's second line: the branch, else the folder's name.
            let place = workspace.branch ?? (workspace.directory.isEmpty ? nil : (workspace.directory as NSString).lastPathComponent)
            for tab in workspace.tabs where !tab.isProvisional {
                let kind: ShareDestination.Kind
                switch tab.kind {
                case .agent: kind = .agent
                case .terminal: kind = .terminal
                case .browser, .simulator: continue
                }
                destinations.append(ShareDestination(
                    id: ShareDestination.tabID(kind: kind, macID: workspace.macID, workspaceID: workspace.id, tabID: tab.id),
                    kind: kind, title: tab.title.isEmpty ? workspace.title : tab.title, workspaceTitle: workspace.title,
                    macID: workspace.macID, macName: names[workspace.macID], workspaceID: workspace.id, tabID: tab.id,
                    harness: tab.harness, activityAt: workspace.hasActivityTime ? workspace.lastActivityAt : nil,
                    workspaceIcon: workspace.icon, workspacePlace: place))
                if destinations.count >= maxDestinations { break }
            }
            if destinations.count >= maxDestinations { break }
        }
        return ShareSnapshot(account: .ready, userID: userID,
                             macs: macs.map { ShareSnapshot.Mac(id: $0.id, name: $0.name, isOnline: $0.isOnline) },
                             destinations: destinations, writtenAt: now, look: look)
    }

    /// The app's accent as the sheet draws its send button (``CmuxMobileAccentTheme``).
    @MainActor static func look(_ theme: CmuxMobileAccentTheme = .shared) -> ShareSnapshot.Look {
        func hex(_ rgba: CmuxMobileRGBA) -> String {
            String(format: "#%02X%02X%02X", Int((rgba.red * 255).rounded()), Int((rgba.green * 255).rounded()),
                   Int((rgba.blue * 255).rounded()))
        }
        let accent = theme.accentToken
        let ink = theme.onAccentToken
        return ShareSnapshot.Look(accentLight: hex(accent.light), accentDark: hex(accent.dark),
                                  onAccentLight: hex(ink.light), onAccentDark: hex(ink.dark))
    }

    /// Writes the shell's snapshot off the main thread (the App Group lookup is a synchronous XPC).
    static func save(shell: ShellModel?) {
        let snapshot: ShareSnapshot
        if let shell {
            snapshot = make(store: shell.store, signedIn: shell.auth.isSignedIn, userID: shell.auth.user?.id,
                            chiefMacID: ChiefSources.shared.primary.macID, chiefAvatar: ChiefSources.shared.primary.avatar,
                            look: look())
        } else {
            snapshot = ShareSnapshot(account: .signedOut, userID: nil, macs: [], destinations: [])
        }
        Task.detached(priority: .utility) {
            guard let space = await ShareSpace.resolved() else { return }
            do {
                if try space.snapshot.write(snapshot) {
                    log.info("share snapshot: \(snapshot.destinations.count, privacy: .public) destination(s)")
                }
            } catch {
                log.error("share snapshot not written: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
#endif
