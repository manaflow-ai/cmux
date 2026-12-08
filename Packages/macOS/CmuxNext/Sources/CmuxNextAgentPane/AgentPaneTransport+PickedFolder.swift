import Foundation

extension AgentPaneTransport {
    /// A folder the user picked in the native Open panel (New Tab > Add project > Local folder,
    /// `project.browse`): a root from then on, like Choose Folder…'s pick, so the page's requests
    /// about its project (the folder's own harnesses) pass the folder check, also for a folder the
    /// project scan never lists (cx-nkyvn: one under `~/.cache`). Never the home folder or above
    /// it: that stays the user's answer to the home question (`workspace.useFolder`). Returns `path`.
    func pick(_ path: String) async -> String {
        let homeFolder = homeFolder
        let (picked, home) = await Task.detached {
            (AcpmuxPathPolicy.canonical(path).flatMap { AcpmuxPathPolicy.isDirectory($0) ? $0 : nil },
             homeFolder.flatMap(AcpmuxPathPolicy.canonical))
        }.value
        guard let picked, picked != "/" else { return path }
        if let home, AcpmuxPathPolicy.contains(root: picked, path: home) { return path }
        grant(picked)
        // The panel's Open is the person's click however long the panel stayed open (past the gesture's lifetime): it
        // goes on to the chat that starts there, a Cloud start sent from the pick included (``pickCredit``).
        if socket != nil { pickCredit.give(connection: current, at: gestures.uptime) }
        // The native Open panel is an explicit user folder-open action. Record the same choice in
        // acpmux so its harness trust gate does not ask a second time for this folder.
        await trustPicked(picked)
        return path
    }

    /// A page frame's folder check spent the person's gesture to make a folder it names a root (a typed folder, or one
    /// of the New Tab page's scan): the gesture goes on to a Cloud start sent from it (``pickCredit``), as a folder
    /// pick's does (``grantPicked(_:carryGesture:trust:)``). The New Tab page reads the Cloud folder's agents and start
    /// mode (`_acpmux/harnesses`, `_acpmux/start_mode`) as the person sends, and that read took the Send's only gesture,
    /// so the start, whose folder the tab's own roots do not hold, came back `transport.gesture_required` ("Click the
    /// choice again to apply it.", cmux#74726). A local start carries it as its own (``startCredit``) instead.
    func keepFolderGesture(for facts: Facts, connection id: Int) {
        guard !facts.startsLocalSession else { return }
        pickCredit.give(connection: id, at: gestures.uptime)
    }

    /// Folders of the New Tab page's scan a frame used, picked by the gesture it spent: roots from now on, and the
    /// gesture goes on to a Cloud start (``keepFolderGesture(for:connection:)``).
    func grantScanned(_ folders: [String], keepingGestureFor facts: Facts, connection id: Int) {
        addedRoots += folders.filter { !addedRoots.contains($0) }
        keepFolderGesture(for: facts, connection: id)
    }
}
