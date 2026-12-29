public import CmuxNextCompat
import Foundation

/// Stash (a native OneTab, `stash-v1`) on this Mac's daemon: Save and Close, its Undo, and the
/// Stashed Tabs page's restore and delete (the page reads `stash.list` and imports through the
/// daemon itself, and hears `stash-changed`). Restore runs here because only the app knows the pane
/// a page reopens in and shows what came back.
@MainActor
public final class StashService {
    private weak var host: (any StashHost)?
    private let fallbackConnecting: String
    private let daemonType: any StashDaemonEndpoint.Type

    /// Creates the service over `host`'s daemon.
    /// - Parameter host: The App's side of Stash; held weakly.
    public init(host: any StashHost) {
        self.host = host
        let daemon = host.localDaemon
        fallbackConnecting = daemon.daemonConnectingMessage
        daemonType = type(of: daemon)
    }

    /// Whether `daemon` keeps stashes; without it no stash UI shows. Only this Mac's daemon.
    func serves(_ daemon: any StashDaemonEndpoint) -> Bool { daemon.isLocal && daemon.supports(daemon.stashCapability) }

    /// The reason Save and Close of tabs (`workspaces` false) or of whole workspaces is unavailable,
    /// or nil while this Mac's daemon keeps them (`stash-v1`, `stash-workspaces-v1`).
    public func unavailableReason(workspaces: Bool = false) -> String? {
        guard let daemon = host?.localDaemon else { return fallbackConnecting }
        let capability = workspaces ? daemon.stashWorkspacesCapability : daemon.stashCapability
        guard daemon.isLocal, daemon.supports(daemon.stashCapability), daemon.supports(capability) else {
            return daemon.missingCapabilityMessage(capability)
        }
        return nil
    }

    /// The browser engine imported pages reopen in (`browser.defaultEngine`, WebKit without Chromium).
    public var importEngine: String { host?.stashImportEngine ?? "webkit" }

    /// Closes browser pages `tabs` (this Mac's) into one stash named after the first one's
    /// workspace. Returns the stash's id.
    public func stash(tabs: [String]) async throws -> String {
        do { return try await daemon().stashTabs(tabs) } catch { throw failure(error) }
    }

    /// Closes workspaces `workspaces` (this Mac's) whole, every tab and its terminal, into one
    /// stash named `name` (else the workspace's name for one). Returns the stash's id.
    public func stash(workspaces: [String], name: String?) async throws -> String {
        do {
            let endpoint = try daemon()
            if let reason = unavailableReason(workspaces: true) { throw daemonType.makeActionFailure(reason) }
            return try await endpoint.stashWorkspaces(workspaces, name: name)
        } catch { throw failure(error) }
    }

    /// Brings every member of stash `id` back where it was (a Save and Close's Undo) and shows
    /// it: whole workspaces as workspaces, pages in their panes.
    public func restoreAll(_ id: String, workspaces: Bool) async throws {
        try await restore(id, members: nil, inNewWorkspace: false, showAsWorkspace: workspaces)
    }

    /// Reopens `members` of stash `id` (every member for nil), where they were or in one new
    /// workspace, and shows them. `here` puts a page whose pane is gone in the active window's
    /// focused pane.
    public func restore(_ id: String, members: [String]?, inNewWorkspace: Bool, showAsWorkspace: Bool? = nil) async throws {
        do {
            let endpoint = try daemon()
            guard let reopened = try await endpoint.restoreStash(id, members: members, inNewWorkspace: inNewWorkspace,
                                                                 pane: host?.stashRestorePane),
                  let host else { return }
            host.showRestored(reopened, asWorkspace: showAsWorkspace ?? inNewWorkspace)
        } catch { throw failure(error) }
    }

    /// Deletes `members` of stash `id` (the whole stash for nil) for good.
    public func delete(_ id: String, members: [String]?) async throws {
        do { try await daemon().deleteStash(id, members: members) } catch { throw failure(error) }
    }

    private func daemon() throws -> any StashDaemonEndpoint {
        guard let daemon = host?.localDaemon else { throw daemonType.makeActionFailure(fallbackConnecting) }
        return daemon
    }

    /// `error` as the user-facing reason the page shows.
    private func failure(_ error: any Error) -> any Error {
        if daemonType.isActionFailure(error) { return error }
        guard let daemon = host?.localDaemon else { return daemonType.makeActionFailure(String(describing: error)) }
        return daemonType.makeActionFailure(daemon.describeFailure(error))
    }
}
