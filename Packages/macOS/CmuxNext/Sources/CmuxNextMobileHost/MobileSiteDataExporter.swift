public import CmuxNextBrowserCore
public import CmuxNextMobile
import CmuxNextWakeups
import Foundation

/// Platform read glue; no phone authorization or registrable-domain policy lives here.
@MainActor
public struct MobileSiteDataExporter {
    /// Engine-neutral state sampled around each asynchronous engine read.
    public struct Snapshot: Equatable {
        public let profileID: String
        public let incognito: Bool
        public let agentsProfile: Bool
        /// The documents the tab committed (`BrowserTabState.commits`): it moves on a same-URL reload too, so storage
        /// read from another document than the cookies' never goes with them.
        public let commits: Int

        public init(profileID: String, incognito: Bool, agentsProfile: Bool, commits: Int) {
            self.profileID = profileID
            self.incognito = incognito
            self.agentsProfile = agentsProfile
            self.commits = commits
        }
    }

    private let snapshot: () -> Snapshot
    private let isCurrent: () -> Bool
    private let readCookies: () async throws -> [BrowserCookie]
    private let evaluate: (String, BrowserScriptWorld, BrowserScriptGesture) async throws -> BrowserJSValue

    /// The App supplies registry lookups and engine operations, without importing its UI engine here.
    /// `identity` returns the engine page object; replacements invalidate an in-flight export.
    public init<Model: AnyObject, Page>(model: Model?, currentModel: @escaping () -> Model?,
        page: @escaping (Model) -> Page?, identity: @escaping (Page) -> AnyObject,
        snapshot: @escaping (Model, Page) -> Snapshot,
        readCookies: @escaping (Page) async throws -> [BrowserCookie],
        evaluate: @escaping (Page, String, BrowserScriptWorld, BrowserScriptGesture) async throws -> BrowserJSValue) throws {
        guard let model, let source = page(model) else { throw MobileSiteDataExportError.unavailable }
        let sourceIdentity = identity(source)
        self.snapshot = { snapshot(model, source) }
        self.isCurrent = {
            guard currentModel() === model, let currentPage = page(model) else { return false }
            return identity(currentPage) === sourceIdentity
        }
        self.readCookies = { try await readCookies(source) }
        self.evaluate = { try await evaluate(source, $0, $1, $2) }
    }

    /// How long the page has to answer for its storage. A page that is still loading, or busy, may not answer: its
    /// cookies go without it, well inside the supervisor's 4 s for the whole read.
    static let storageLimit: Duration = .milliseconds(1200)
    /// Reads of the pair (cookies, then storage) before the cookies go alone.
    static let attempts = 2

    /// The tab's cookies for the asked site, and its page's storage when the page can give it.
    ///
    /// The cookies come from the profile's jar, so they are right whatever the page is doing. A page the phone opens is
    /// usually one the Mac just opened: still loading, on its way through a sign-in redirect, or moved on by its own
    /// router. Refusing those (as this did until 2026-12) opened the page signed out for good. Storage belongs to the
    /// document that answered: it goes only when no other document committed since the cookies were read.
    public func read(_ request: MobileHostSiteDataRequest) async throws -> MobileHostSiteData {
        let initial = snapshot()
        // Incognito pages stay hidden from other devices. The Agents profile is the person's too and goes like any
        // other (T45, Aziz 2026-12-06: "everything should be allowed by default").
        guard !initial.incognito else { throw MobileSiteDataExportError.privateProfile }
        func checkTab() throws {
            try Task.checkCancellation()
            let now = snapshot()
            guard isCurrent(), now.profileID == initial.profileID, !now.incognito else {
                throw MobileSiteDataExportError.pageChanged
            }
        }
        try checkTab()
        var cookies: [BrowserCookie] = []
        var storage = Storage()
        for _ in 0..<Self.attempts {
            let document = snapshot().commits
            cookies = try await readCookies()
            try checkTab()
            let read = await readStorage(site: request.site)
            try checkTab()
            // The page would not answer: asking again costs the cookies their time.
            guard let read else { break }
            if snapshot().commits == document { storage = read; break }
        }
        // The engine API reads a profile jar. Keep unrelated sites out of hostd's bounded
        // control line; Rust independently applies its authoritative site filter again.
        let siteCookies = cookies.filter { Self.on($0.domain, site: request.site) }
        return MobileHostSiteData(profileID: initial.profileID, agentsProfile: initial.agentsProfile,
            incognito: initial.incognito, cookies: siteCookies.map { cookie in
                // An expiry past Int64 milliseconds is one no session outlives: the cookie goes as a session cookie.
                let expiresMS = cookie.expires.flatMap { Int64(exactly: ($0.timeIntervalSince1970 * 1000).rounded(.towardZero)) }
                return MobileHostSiteData.Cookie(name: cookie.name, value: cookie.value, domain: cookie.domain,
                    path: cookie.path, expiresMS: expiresMS,
                    secure: cookie.secure, httpOnly: cookie.httpOnly, sameSite: cookie.sameSite,
                    partitionSite: cookie.partitionSite, partitionCrossSiteAncestor: cookie.partitionCrossSiteAncestor)
            }, localStorage: storage.local, sessionStorage: storage.session)
    }

    private struct Storage {
        var local: [MobileHostSiteData.StorageArea] = []
        var session: [MobileHostSiteData.StorageArea] = []
    }

    private static func on(_ domain: String, site: String) -> Bool {
        let domain = domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return domain == site || domain.hasSuffix("." + site)
    }

    /// The page's storage, or nil when it did not answer in time, refused (a page without storage throws) or is on
    /// another site than the one asked for.
    private func readStorage(site: String) async -> Storage? {
        // An isolated world prevents the page replacing Storage/JSON getters. No activation is granted.
        guard case .object(let object)? = await answer(within: Self.storageLimit),
              let origin = object["origin"]?.stringValue,
              let host = URL(string: origin)?.host(percentEncoded: false), Self.on(host, site: site) else { return nil }
        func areas(_ key: String) -> [MobileHostSiteData.StorageArea] {
            guard case .array(let raw)? = object[key] else { return [] }
            let items: [[String]] = raw.compactMap { item in
                guard case .array(let pair) = item, pair.count == 2,
                      let key = pair[0].stringValue, let value = pair[1].stringValue else { return nil }
                return [key, value]
            }
            return items.isEmpty ? [] : [.init(origin: origin, items: items)]
        }
        return Storage(local: areas("local"), session: areas("session"))
    }

    /// Whichever comes first: the page's answer or the limit. An engine read does not stop when cancelled, so the wait
    /// ends without it.
    private func answer(within limit: Duration) async -> BrowserJSValue? {
        let first = FirstAnswer()
        let timer = DemandTimer(owner: "MobileSiteDataExporter.storage")
        let evaluate = evaluate
        // task-owner: one page read; its answer after the limit is dropped by `FirstAnswer`.
        let read = Task { first.give(try? await evaluate(Self.storageScript, .isolated, .cmux)) }
        timer.schedule(after: limit) { @MainActor in first.give(nil) }
        let value = await first.value()
        timer.cancel()
        read.cancel()
        return value
    }

    @MainActor private final class FirstAnswer {
        private var given: BrowserJSValue??
        private var waiting: CheckedContinuation<BrowserJSValue?, Never>?

        func give(_ value: BrowserJSValue?) {
            guard given == nil else { return }
            given = .some(value)
            waiting?.resume(returning: value)
            waiting = nil
        }

        func value() async -> BrowserJSValue? {
            if let given { return given }
            return await withCheckedContinuation { waiting = $0 }
        }
    }

    /// Both storage areas, smallest items first up to a budget: a sign-in's tokens are small, and one large cache
    /// entry must not cost the page its sign-in. The budget leaves room for JSON's escapes in hostd's 2 MiB line.
    private static let storageScript = #"""
    (() => {
      const encoder = new TextEncoder();
      let budget = 1048576;
      const read = (name) => {
        const items = [];
        try {
          const storage = window[name];
          for (let i = 0; i < storage.length; i++) {
            const key = storage.key(i);
            const value = key === null ? null : storage.getItem(key);
            if (value === null) continue;
            items.push([key, value, encoder.encode(key).length + encoder.encode(value).length]);
          }
        } catch (_) { return []; }
        items.sort((a, b) => a[2] - b[2]);
        const kept = [];
        for (const [key, value, size] of items) {
          if (size > budget) break;
          budget -= size;
          kept.push([key, value]);
        }
        return kept;
      };
      return {origin: location.origin, session: read('sessionStorage'), local: read('localStorage')};
    })()
    """#
}

public enum MobileSiteDataExportError: Error, Equatable {
    case unavailable
    case privateProfile
    case pageChanged
}
