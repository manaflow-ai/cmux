public import AppKit

extension AgentPaneLaunchImages {
    /// Asks every visible painted view in `entries` to flush its chat HTML snapshot before quit,
    /// then captures their launch images concurrently so multi-pane and multi-window relaunches do
    /// not serialize screenshot waits.
    @MainActor
    public static func captureShownForQuit(_ entries: [(slot: String, view: AgentPaneView)],
                                           requestSnapshots: Bool = false) async -> [String: NSImage?] {
        if requestSnapshots {
            for entry in entries where entry.view.model.hasPainted {
                _ = entry.view.pageEvents?.publish(.chatSnapshotWrite)
            }
        }
        var images: [String: NSImage?] = [:]
        var toCapture: [(slot: String, view: AgentPaneView)] = []
        for entry in entries {
            if entry.view.model.hasPainted {
                toCapture.append(entry)
            } else {
                images[entry.slot] = .some(nil)
            }
        }
        if toCapture.count <= 1 {
            if let only = toCapture.first { images[only.slot] = .some(await only.view.pageImage(for: .launch)) }
            return images
        }
        await withTaskGroup(of: (String, NSImage?).self) { group in
            for entry in toCapture {
                group.addTask { @MainActor in
                    (entry.slot, await entry.view.pageImage(for: .launch))
                }
            }
            for await (slot, image) in group {
                images[slot] = .some(image)
            }
        }
        return images
    }
}
