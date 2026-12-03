import AppKit
import CmuxNextTabs

extension AgentTabStore {
    /// The agent views on screen but `isIncognito`'s, by saved-page slot, each with its page once painted: saved for the next launch (`AgentPaneLaunchImages`).
    func shownPageImages(but isIncognito: (AgentTabKey) -> Bool) async -> [String: NSImage?] {
        var images: [String: NSImage?] = [:]
        for (key, view) in views where view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor {
            let scoped = resolvedKey(key), macs = frontedChats.macs(showing: scoped)
            let slots = !isIncognito(scoped) ? (macs.isEmpty ? [scoped] : macs).filter { !isIncognito($0) } : []
            guard !slots.isEmpty else { continue }
            let image = view.model.hasPainted ? await view.pageImage() : nil
            for slotKey in slots { images[launchImages.slot(slotKey.key, machine: slotKey.machine)] = .some(image) }
        }
        return images
    }
}
