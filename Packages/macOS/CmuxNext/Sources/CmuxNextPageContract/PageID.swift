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
        firstParty.contains(asciiLowercased(id))
    }

    /// Whether no app may use `id`: a first-party id, or anything in the reserved `cmux.` namespace
    /// (including ids no shipped page uses yet, such as `cmux.agentx`).
    public static func isReserved(_ id: String) -> Bool {
        var copy = id
        let hasCmuxPrefix = copy.withUTF8 { b -> Bool in
            guard b.count >= 4 else { return false }
            guard (b[0] | 0x20) == 0x63 && (b[1] | 0x20) == 0x6D &&
                  (b[2] | 0x20) == 0x75 && (b[3] | 0x20) == 0x78 else { return false }
            return b.count == 4 || b[4] == 0x2E
        }
        if hasCmuxPrefix { return true }
        return firstParty.contains(asciiLowercased(id))
    }

    /// Lowercases `text` without allocating when it is already lowercase ASCII.
    static func asciiLowercased(_ text: String) -> String {
        var copy = text
        var hasUpper = false
        let isASCII = copy.withUTF8 { bytes -> Bool in
            for b in bytes {
                if b >= 0x80 { return false }
                if b >= 0x41 && b <= 0x5A { hasUpper = true }
            }
            return true
        }
        if !isASCII { return text.lowercased() }
        if !hasUpper { return text }
        return copy.withUTF8 { src in
            String(unsafeUninitializedCapacity: src.count) { dst in
                for i in 0..<src.count {
                    let b = src[i]
                    dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
                return src.count
            }
        }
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
        var idCopy = id
        var hasDot = false
        var prevDot = false
        var hasUpper = false
        let validHost = idCopy.withUTF8 { bytes -> Bool in
            let n = bytes.count
            guard n >= 3, bytes[0] != 0x2E, bytes[n - 1] != 0x2E else { return false }
            for b in bytes {
                if b == 0x2E {
                    if prevDot { return false }
                    hasDot = true
                    prevDot = true
                } else {
                    prevDot = false
                    if b >= 0x61 && b <= 0x7A { continue }
                    if b >= 0x41 && b <= 0x5A { hasUpper = true; continue }
                    if (b >= 0x30 && b <= 0x39) || b == 0x2D { continue }
                    return false
                }
            }
            return hasDot
        }
        guard validHost else { throw .invalidID(id) }
        let host = hasUpper ? PageID.asciiLowercased(id) : id
        var hostCopy = host
        for ns in namespaces {
            if PageID.isReserved(ns) || !Self.asciiLowerHasNamespacePrefix(ns, host: &hostCopy) {
                throw .reservedNamespace(ns)
            }
        }
        // An app's own content decides what sits under a click that only brings the window forward.
        // The router's built-in host ops (window, history, popups, menus) are not the app's: it reaches
        // only its namespaces.
        return PageDescriptor(id: host, resource: resource, namespaces: namespaces, entry: entry, acceptsFirstMouse: false,
                              servesHostOps: false)
    }

    private static func asciiLowerHasNamespacePrefix(_ ns: String, host: inout String) -> Bool {
        var nsCopy = ns
        let fast: Bool? = nsCopy.withUTF8 { nb in
            host.withUTF8 { hb in
                let hLen = hb.count
                guard nb.count > hLen, nb[hLen] == 0x2E else {
                    for b in nb where b >= 0x80 { return nil }
                    return false
                }
                for i in 0..<hLen {
                    let b = nb[i]
                    if b >= 0x80 { return nil }
                    let norm = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if norm != hb[i] { return false }
                }
                return true
            }
        }
        return fast ?? ns.lowercased().hasPrefix(host + ".")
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
        let key = asciiLowercased(id)
        PageBundledRoots.registeredRoots.withLock { roots in
            if roots[key] == nil { roots[key] = root }
        }
    }

    /// The bundled root registered for `id`, else nil.
    static func bundledRoot(for id: String) -> URL? {
        let key = asciiLowercased(id)
        return PageBundledRoots.registeredRoots.withLock { $0[key] }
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
