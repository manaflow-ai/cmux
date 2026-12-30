public import Foundation
import CmuxNextFirstPartyPages
import os

/// Page ids and their trust (coordinator rule from the P8 review): a page id is its origin host
/// (`cmux-page://<id>`), and a first-party host inherits first-party access (`cmux.agent` reaches
/// acpmux). So the host keeps one table of first-party ids, every `cmux.` id is first party, and no
/// app manifest or third-party page can claim or be served under one. The browser lead's CEF
/// scheme registration reads the same table.
public nonisolated struct PageID {
    public nonisolated init() {}
    /// First-party pages the app ships (``FirstPartyPages/ids``, one table with the daemon page
    /// listener's admitted origins). A page missing here gets the strict CSP whatever its
    /// descriptor asks for (``PageDescriptor``).
    public static var firstParty: Set<String> { FirstPartyPages.ids }

    /// Every first-party document built into the app bundle (`FirstPartyPages.shippedIDs`).
    public static var shipped: Set<String> { FirstPartyPages.shippedIDs }

    /// Whether `id` is a first-party page in the table (it gets first-party access).
    public static func isFirstParty(_ id: String) -> Bool {
        firstParty.contains(id.lowercased())
    }

    /// Whether no app may use `id`: a first-party id, or anything in the reserved `cmux.` namespace
    /// (including ids no shipped page uses yet, such as `cmux.agentx`).
    public static func isReserved(_ id: String) -> Bool {
        let lowered = id.lowercased()
        return isFirstParty(lowered) || lowered == "cmux" || lowered.hasPrefix("cmux.")
    }

    /// Why an app page was refused.
    public enum Refusal: Error, Sendable, Equatable {
        /// The id is a first-party id or in the reserved `cmux.` namespace.
        case reservedID(String)
        /// The page asks for a `cmux.` op namespace (first-party ops are reached through scopes).
        case reservedNamespace(String)
        /// The id is not a reverse-DNS app id a URL host can carry.
        case invalidID(String)
    }
}

public extension PageDescriptor {
    /// A page an app manifest declares (third party or first-party app code outside the host
    /// table). Its id must be the app's reverse-DNS id, never a first-party id, and its namespaces
    /// must be its own; it gets no native ops and runs no registry actions. `entry` is the file
    /// `/` serves (a name or a nested path inside the root, else `index.html`).
    static func appPage(id: String, resource: String, namespaces: [String],
                        entry: String = "index.html") throws(PageID.Refusal) -> PageDescriptor {
        guard !PageID.isReserved(id) else { throw .reservedID(id) }
        let host = id.lowercased()
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix("."), !host.contains(".."),
              host.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 45 }) else { throw .invalidID(id) }
        if let reserved = namespaces.first(where: { PageID.isReserved($0) || !$0.lowercased().hasPrefix(host + ".") }) {
            throw .reservedNamespace(reserved)
        }
        // An app's own content decides what sits under a click that only brings the window forward.
        // The router's built-in host ops (window, history, popups, menus) are not the app's: it reaches
        // only its namespaces.
        return PageDescriptor(id: host, resource: resource, namespaces: namespaces, entry: entry, acceptsFirstMouse: false,
                              servesHostOps: false)
    }
}

private nonisolated enum PageBundledRoots {
    static let registeredRoots = OSAllocatedUnfairLock<[String: URL]>(initialState: [:])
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

public nonisolated extension PageDescriptor {
    /// The diff page's root: the one webviews-app build (`markdown-viewer/webviews-app` in the
    /// app bundle's resources, built by scripts/build-webviews-app.sh), not a copy under this
    /// module's `Resources/pages/`. Its files live outside this module, so the app registers the
    /// root once at launch with ``registerDiffRoot(appResources:)``; the DEBUG override
    /// `CMUX_NEXT_PAGE_ROOT_cmux_diff` still wins for the page dev loop. The one place to change
    /// if the page moves.
    static let diffResource = "webviews-app"
    /// The diff page's entry html inside ``diffResource`` (named by the S3 lane).
    static let diffEntry = "diff-page.html"
    /// Where the diff page's root sits inside the app bundle's resources directory.
    static func diffRoot(inAppResources resources: URL) -> URL {
        resources.appending(path: "markdown-viewer", directoryHint: .isDirectory)
            .appending(path: diffResource, directoryHint: .isDirectory)
    }
}
