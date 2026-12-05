import CmuxMobileModel
import SwiftUI

/// cmux on a Mac is still starting while the list waits for it (the cold Mac app, T16): the Mac's host
/// holds the list's channel and says so (`MacStarting`), and the list says "Starting cmux on <Mac>…" in
/// place of "Loading workspaces…" or "Updating…", so a Mac that just woke or logged in reads as on its way,
/// never as dead.
extension WorkspacesList {
    /// The Mac the page waits on that says it is starting: the Mac in scope, else the first listed one.
    var startingMac: (mac: MacDevice, starting: MacStarting)? {
        guard store.tracksMacData else { return nil }
        let candidates = scope.macID.map { id in macs.filter { $0.id == id } } ?? macs
        for mac in candidates {
            if let starting = store.macStartingNow(mac.id) { return (mac, starting) }
        }
        return nil
    }

    /// What the placeholder rows say while that Mac starts.
    func startingCaption(_ note: (mac: MacDevice, starting: MacStarting)) -> LocalizedStringKey {
        let name = displayName(note.mac)
        return switch note.starting.step {
        case .starting: "Starting cmux on \(name)…"
        case .restoring: "Restoring workspaces on \(name)…"
        }
    }

    /// The same words for the navigation subtitle.
    func startingSubtitle(_ note: (mac: MacDevice, starting: MacStarting)) -> String {
        let name = displayName(note.mac)
        return switch note.starting.step {
        case .starting: "Starting cmux on \(name)…"
        case .restoring: "Restoring workspaces on \(name)…"
        }
    }
}
