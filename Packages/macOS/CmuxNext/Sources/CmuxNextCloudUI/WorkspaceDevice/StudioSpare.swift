import AppKit
import CmuxNextCompat
package import CmuxNextDaemon
import CmuxNextWakeups

/// One local surface, independent of the number of offered host shells.
/// Its model never belongs to a live store before the user's gesture.
/// Lark's window handoff makes the prepared view the real workspace view.
@MainActor final class StudioSpare {
    let offer: StudioWarmFrame
    let item: StudioWork
    let model: WorkspaceModel

    init(_ offer: StudioWarmFrame, device: StudioDevice) {
        self.offer = offer
        let shell = StudioTab(.terminal, id: offer.tab, agent: device.layout.preferences.agent)
        let pane = StudioPane(shell)
        let work = StudioWork(id: offer.work, template: offer.template, panes: [pane], focused: pane.id)
        item = work
        model = device.store.prepareWorkspace(device.projection.snapshot(work, title: device.title))
    }
}

extension StudioDevice {
    func discardSpare() {
        refill?.cancel()
        refill = nil
        guard let old = spare else { return }
        spare = nil
        host?.releaseDeviceWorkspace(old.model)
        if terminals[old.offer.tab] != nil { host?.releaseDeviceTerminal("tab_" + old.offer.tab) }
    }

    /// One spare per app, even with multiple windows or many host offers.
    /// A memory warning withdraws its local model without claiming the shell.
    package func prepareNextShell() {
        guard online, layout.preferences.mode == .terminal, layout.preferences.warm,
              !offers.isEmpty, host?.canWarmWorkspace == true else { discardSpare(); return }
        if let spare {
            if offers.first?.receipt == spare.offer.receipt, spare.offer.expires > Date().timeIntervalSince1970 * 1000 + 1500 {
                host?.prepareDeviceWorkspace(spare.model)
                return
            }
            discardSpare()
        }
        guard refill == nil else { return }
        // task-owner: one coalesced fill. discardSpare cancels it before a
        // connection or window can be recycled.
        refill = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            refill = nil
            let now = Date().timeIntervalSince1970 * 1000
            offers.removeAll { $0.template != layout.preferences.template || $0.expires <= now + 1500 }
            guard spare == nil, online, let offer = offers.first,
                  layout.preferences.warm, layout.preferences.mode == .terminal,
                  host?.canWarmWorkspace == true, terminals[offer.tab] == nil,
                  !layout.works.contains(where: { $0.id == offer.work }), tab(offer.tab) == nil else { return }
            let seat = StudioSpare(offer, device: self)
            spare = seat
            host?.prepareDeviceWorkspace(seat.model)
        }
    }

    package var preparedModel: WorkspaceModel? { spare?.model }

    func claimSpare(_ offer: StudioWarmFrame?, mode: StudioMode) -> StudioSpare? {
        guard let seat = spare else { return nil }
        guard let offer else { if mode != .chat { discardSpare() }; return nil }
        guard mode == .terminal, seat.offer.receipt == offer.receipt, seat.offer.work == offer.work,
              seat.offer.tab == offer.tab, terminals[offer.tab]?.state == .primed(offer.receipt) else {
            discardSpare()
            return nil
        }
        spare = nil
        return seat
    }
}
