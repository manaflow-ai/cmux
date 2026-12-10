import Foundation

extension AgentPaneTransport {
    /// ``roots``, after the canonical forms it reads (``AcpmuxPaneSessions/paths``: the home folder and
    /// each session's folder) were read fresh off the main actor, so a frame's path check gets an exact
    /// scope and the main thread never runs the `realpath` itself (#79699: 1144 ms on a loaded Mac).
    func preparedRoots() async -> [String] {
        let folders = [homeFolder].compactMap { $0 } + sessions.allFolders()
        if !folders.isEmpty { await sessions.paths.resolve(folders) }
        return roots()
    }
}
