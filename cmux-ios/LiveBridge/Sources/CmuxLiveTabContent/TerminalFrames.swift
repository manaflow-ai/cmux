import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import UIKit

/// Each terminal tab's page as last seen: the still its next page shows at once while it attaches.
///
/// A frame lives on disk, filed under its account, Mac and tab (`TerminalFrameStore`), so a cold
/// launch that restores a tab shows it. Memory holds a frame only while it is not on disk: no
/// account to file it under, or a write that has not landed. A memory warning lets those go.
@MainActor
final class TerminalFrames {
    /// Frames kept across launches. Nil: kept in memory only.
    var store: TerminalFrameStore? = .standard
    /// Cooled tabs' frames that are not on disk.
    private var inMemory: [TerminalFrameKey: UIImage] = [:]
    /// Frames being encoded and written, by key: a tab shown again before its frame is on disk
    /// takes it from here.
    private var beingWritten: [TerminalFrameKey: UIImage] = [:]
    /// The identity each live host's frame was filed under when the host was built, so a frame
    /// stays with the account that owned it even if the sign-in changes later.
    private var hostKeys: [String: TerminalFrameKey] = [:]
    private var lifecycle = TerminalFrameLifecycle()

    init() {
        // A cooled tab's frame in memory is only a still for its next page: it can go.
        MemoryPressure.shared.register(self) { [weak self] in self?.inMemory = [:] }
    }

    /// Where a tab's frame is filed. Nil without an account or a Mac: such a frame is never read
    /// from or written to disk.
    func key(_ ref: TerminalRef, accountID: String?) -> TerminalFrameKey? {
        guard let accountID, !accountID.isEmpty, !ref.macID.isEmpty else { return nil }
        return TerminalFrameKey(accountID: accountID, macID: ref.macID, surfaceID: ref.tabID)
    }

    /// The identity the tab's current host was built under.
    func hostKey(_ tabID: String) -> TerminalFrameKey? { hostKeys[tabID] }

    /// The frame a new host starts on: the one kept in memory, the one being written, the page of
    /// the host it replaces, else the tab's file.
    func frame(for key: TerminalFrameKey?, replacing previous: TerminalModel?) -> UIImage? {
        var frame = key.flatMap { inMemory.removeValue(forKey: $0) ?? beingWritten[$0] } ?? previous?.frameToKeep()
        if frame == nil, let key, let data = store?.load(key) { frame = UIImage(data: data) }
        return frame
    }

    /// A host was built for the tab. A live host saves its page as it draws, so the next cold
    /// launch shows what was on screen last.
    func hostBuilt(tabID: String, key: TerminalFrameKey?, model: TerminalModel, isLive: Bool) {
        hostKeys[tabID] = key
        lifecycle.hostBuilt(tabID: tabID)
        guard isLive, let store, let key else { return }
        model.frameSaver = {
            let ticket = store.ticket(for: key)
            return { image in
                if let data = image.jpegData(compressionQuality: 0.7) { store.save(data, for: key, ticket: ticket) }
            }
        }
    }

    /// The tab left the warm set: its page as it is now stays for its next host. Returns where the
    /// frame is now, for the log.
    func cooled(tabID: String, model: TerminalModel) -> String {
        let key = hostKeys.removeValue(forKey: tabID)
        if let key { lifecycle.cooled(tabID: tabID, frameKey: key) }
        // A tab cooled before it drew the Mac's output keeps the frame it had; its blank page
        // never goes over it, in memory or on disk.
        guard let key, let frame = model.frameToKeep() else { return "none" }
        if let store, model.drewLiveOutput {
            write(frame, to: store, key: key)
            return "on disk"
        }
        if let store, FileManager.default.fileExists(atPath: store.url(for: key).path) { return "on disk" }
        inMemory[key] = frame
        return "in memory"
    }

    /// The tab closed: its frames go, in memory and on disk.
    func released(tabID: String) {
        let key = hostKeys.removeValue(forKey: tabID)
        lifecycle.release(tabID: tabID, hostFrameKey: key) { frameKey in
            inMemory[frameKey] = nil
            beingWritten[frameKey] = nil
            store?.remove(frameKey)
        }
    }

    /// The app goes to the background: each live page's frame goes to disk, encoded off the main
    /// thread.
    func save(_ live: [(tabID: String, model: TerminalModel)]) {
        guard let store else { return }
        for (tabID, model) in live {
            guard let key = hostKeys[tabID] else { continue }
            model.captureSnapshot()
            if let frame = model.frameForSaving() { write(frame, to: store, key: key) }
        }
    }

    /// Every host went away (another account).
    func reset() {
        hostKeys = [:]
        lifecycle.reset()
        inMemory = [:]
        beingWritten = [:]
    }

    /// Writes `frame` as the tab's JPEG on a utility task. The ticket is taken now, so a later
    /// frame or a removal wins over this one.
    private func write(_ frame: UIImage, to store: TerminalFrameStore, key: TerminalFrameKey) {
        let ticket = store.ticket(for: key)
        beingWritten[key] = frame
        Task.detached(priority: .utility) { [weak self] in
            if let data = frame.jpegData(compressionQuality: 0.7) { store.save(data, for: key, ticket: ticket) }
            await self?.written(frame, key: key)
        }
    }

    private func written(_ frame: UIImage, key: TerminalFrameKey) {
        guard beingWritten[key] === frame else { return }
        beingWritten[key] = nil
    }
}
