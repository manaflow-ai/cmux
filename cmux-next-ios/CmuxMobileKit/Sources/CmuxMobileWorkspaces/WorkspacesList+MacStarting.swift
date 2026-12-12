#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// cmux on a Mac is still starting while the list waits for it (the cold Mac app, T16): the Mac's host
/// holds the list's channel and says so (`MacStarting`), and the list keeps waiting instead of failing.
///
/// What a person sees follows the shared quiet bound (`QuietStatusGate`, 10 s; cmuxterm-hq
/// docs/handbook/connection-state-with-no-action-or-bound.md): a Mac that answers within it changes nothing
/// on screen (the page loads as for any Mac); past it the list says "Starting cmux on <Mac>…" or
/// "Restoring workspaces on <Mac>…" in place of "Loading workspaces…" (and no "Updating…" toast), so a Mac that just
/// logged in or restarted reads as on its way, never as dead.
extension WorkspacesList {
    /// The Mac the page waits on that says it is starting: the Mac in scope, else the first listed one.
    var startingWait: (mac: MacDevice, starting: MacStarting)? {
        guard store.tracksMacData else { return nil }
        let candidates = scope.macID.map { id in macs.filter { $0.id == id } } ?? macs
        for mac in candidates {
            if let starting = store.macStartingNow(mac.id) { return (mac, starting) }
        }
        return nil
    }

    /// ``startingWait`` once it has lasted the quiet bound (``startingNotice``); nil before.
    var startingMac: (mac: MacDevice, starting: MacStarting)? {
        startingNotice.isShown ? startingWait : nil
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

    /// Feeds the page's quiet gate from whether a Mac it waits on says it is starting. Its own view, so a Mac
    /// update re-runs this, not the page (`WorkspacesRefreshWatch` does the same for "Updating…").
    struct MacStartingWatch: View {
        let host: WorkspacesList
        let gate: QuietStatusGate

        var body: some View {
            // Covered and waiting (`devswitch.workspaces.coveredPause`): nothing is read, no Mac is waited on.
            Color.clear.onChange(of: host.waitsCovered ? nil : host.startingWait?.mac.id, initial: true) { _, id in
                gate.update(down: id != nil)
            }
        }
    }
}
#endif
