import CmuxNextAgentPane; import CmuxNextBookmarks; import CmuxNextBrowser; import CmuxNextCloudUI
import CmuxNextPages; import CmuxNextServer; import CmuxNextSidebar; import CmuxNextTaskManagerPage; import Foundation

/// The cmux-page:// pages the app ships, which Chromium serves. A reserved host
/// (`PageID.isReserved`) is served only for a page the app ships
/// (``descriptors``) and only from that page's bundled resource root inside
/// the app's resources; an app page never gets a reserved host (the shim also
/// refuses one on its app-page call). Serving a page here changes no trust:
/// its CSP is its descriptor's (strict for an id outside the first-party table,
/// `PageID.firstParty`), and only that table's pages reach the daemon.
enum FirstPartyPageSchemes {
    enum Refusal: Error, Equatable {
        /// Not a reserved id, not shipped by the app, or root outside the app's resources.
        case notReserved(String), notShipped(String), outsideBundle(String)
    }

    /// The bundled root of each first-party page that ships one.
    ///
    /// - Parameter registered: The root another module registered for a page id (the viewer pages'
    ///   shared `webviews-app` folder in the app's resources, `PageID.bundledRoot(for:)`).
    nonisolated static func asciiLower(_ s: String) -> String {
        var copy = s
        let fast: String? = copy.withUTF8 { b in
            var upper = false; for x in b { if (x & 0x80) != 0 { return nil }; if x >= 0x41 && x <= 0x5A { upper = true } }
            guard upper else { return s }
            return String(unsafeUninitializedCapacity: b.count) { buf in for i in 0..<b.count { let x = b[i]; buf[i] = (x >= 0x41 && x <= 0x5A) ? (x | 0x20) : x }; return b.count }
        }
        return fast ?? s.lowercased()
    }

    @MainActor static func bundledRoots(registered: (String) -> URL? = PageID.bundledRoot(for:)) -> [String: URL] {
        var roots = [String: URL](minimumCapacity: descriptors.count)
        roots[PageDescriptor.agent.id] = AgentPaneView.bundledPage?.deletingLastPathComponent()
        for page in descriptors where page != .agent { roots[page.id] = page.pagesBundleRoot ?? registered(page.id) }
        return roots.filter { descriptorsByID[$0.key] != nil }
    }

    /// Why `id` may not be served from `root`, nil when it may.
    static func refusal(id: String, root: URL, bundleResources: URL) -> Refusal? {
        refusal(id: id, root: root, outer: bundleResources.standardizedFileURL.resolvingSymlinksInPath().pathComponents)
    }

    private static func refusal(id: String, root: URL, outer: [String]) -> Refusal? {
        guard PageID.isReserved(id) else { return .notReserved(id) }
        guard descriptorsByID[asciiLower(id)] != nil else { return .notShipped(id) }
        return isStrictlyInside(root, outer: outer) ? nil : .outsideBundle(id)
    }

    /// The entries of `roots` that pass ``refusal(id:root:bundleResources:)``.
    static func accepted(roots: [String: URL], bundleResources: URL) -> [String: URL] {
        guard !roots.isEmpty else { return [:] }
        let outer = bundleResources.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return roots.filter { refusal(id: $0.key, root: $0.value, outer: outer) == nil }
    }

    /// Every page the app ships with a bundled root: the first-party table (`FirstPartyPages.ids`)
    /// and the app's other `cmux.` pages, so each can show in Chromium (`PageEnginePolicy` still
    /// keeps a page that cannot on WebKit, with its reason).
    static let descriptors: [PageDescriptor] = [
        .addDevice, .agent, .agentActivity, .apps, .artifacts, .bookmarks, .changelog, .chiefInspector, .chiefUsage,
        .cloud, .cloudPricing, .debugSettings, .diff, .editor, .feed, .files, .github, .glassParity, .groupEditor,
        .history, .homeChannels, .iconPicker, .keybindings, .markdown, .onboarding, .passwords, .serverCards,
        .settings, .setupCard, .stats, .taskManager, .tasks, .terminalHistory,
    ]
    private static let descriptorsByID = Dictionary(descriptors.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

    /// The accepted entries of `roots`, each with its page's own CSP.
    static func entries(roots: [String: URL], bundleResources: URL) -> [String: CEFPageSchemes.Entry] {
        guard !roots.isEmpty else { return [:] }
        let outer = bundleResources.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var out = [String: CEFPageSchemes.Entry](minimumCapacity: roots.count)
        for (id, root) in roots where PageID.isReserved(id) {
            guard let page = descriptorsByID[id], isStrictlyInside(root, outer: outer) else { continue }
            out[id] = CEFPageSchemes.Entry(root: root, csp: page.csp.header, dynamicPrefixes: page.dynamicPrefixes.union(PageArtifactFrame.extraDynamicPrefixes(for: id)).sorted(), entry: page.entry)
        }
        return out
    }

    /// Hands the checked table to Chromium; call before Chromium starts.
    @MainActor static func install(bundle: Bundle = .main) {
        guard let resources = bundle.resourceURL else { return }
        CEFPageSchemes.firstParty = entries(roots: bundledRoots(), bundleResources: resources)
        // A browser tab without a page host uses this for shared chunks and the live web loop.
        CEFPageSchemes.liveFallback = { url, range, live in
            guard let id = url.host.map(asciiLower), let entry = CEFPageSchemes.firstParty[id], let page = descriptorsByID[id] else { return .notFound }
            let answer = await PageWebView.liveChromiumResource(url, range: range, page: page, root: entry.root, bundledOnly: !live)
            return CEFPageResponse(status: answer.status, mimeType: answer.mimeType, body: answer.body, rangeHeaders: answer.rangeHeaders, csp: answer.csp)
        }
    }

    /// Real paths, compared component by component (`Resources2` is not inside `Resources`).
    static func isStrictlyInside(_ url: URL, _ folder: URL) -> Bool {
        isStrictlyInside(url, outer: folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents)
    }

    private static func isStrictlyInside(_ url: URL, outer: [String]) -> Bool {
        let inner = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return inner.count > outer.count && inner.starts(with: outer)
    }
}
