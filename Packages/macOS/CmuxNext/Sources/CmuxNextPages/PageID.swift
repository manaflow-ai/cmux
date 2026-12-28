public import Foundation
import CmuxNextCompat
public import CmuxNextPageContract

private nonisolated enum PageBundledRoots {
    static let registeredRoots = Mutex<[String: URL]>([:])
}

public nonisolated extension PageID {
    /// Names the bundled root of a page the app ships whose files live in another module's resource
    /// bundle (`cmux.agent` in CmuxNextAgentPane, `cmux.agent-activity` in CmuxNextAgentActivity).
    /// Only a reserved (`cmux.`) id, only once: the first registration wins, so a later caller
    /// cannot move a cmux origin to other files. An app manifest has no Swift code and cannot call
    /// it. Registering a root grants no trust: that stays with ``firstParty``.
    static func registerBundledRoot(_ root: URL, for id: String) {
        guard isReserved(id) else { return }
        PageBundledRoots.registeredRoots.withLock { roots in
            if roots[id.lowercased()] == nil { roots[id.lowercased()] = root }
        }
    }

    /// The bundled root registered for `id`, else nil.
    static func bundledRoot(for id: String) -> URL? {
        PageBundledRoots.registeredRoots.withLock { $0[id.lowercased()] }
    }
}
