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
        public let url: String?
        public let navigation: UInt64?
        /// Documents the tab committed (`BrowserTabState.commits`). A same-address reload that finishes between two
        /// samples leaves the address, the (cleared) navigation and the loading flag as they were; only this moves.
        public let documents: Int
        public let isLoading: Bool

        public init(profileID: String, incognito: Bool, agentsProfile: Bool,
                    url: String?, navigation: UInt64?, documents: Int, isLoading: Bool) {
            self.profileID = profileID
            self.incognito = incognito
            self.agentsProfile = agentsProfile
            self.url = url
            self.navigation = navigation
            self.documents = documents
            self.isLoading = isLoading
        }
    }

    /// How long a read waits for the tab's page to finish loading before it reads. The phone asks the moment it
    /// shows a tab the Mac just opened when the person said Always Allow (or allowed it on the phone for a page the
    /// Open New Pages rule put there), often while the Mac still loads it; a read refused then left that page
    /// signed out on the phone. Inside the supervisor's 4 s refusal and hostd's 5 s wait for the answer.
    public static let loadSettle: Duration = .seconds(3)

    private let snapshot: () -> Snapshot
    private let loads: LoadWatch
    private let settle: Duration
    private let isCurrent: () -> Bool
    private let readCookies: () async throws -> [BrowserCookie]
    private let evaluate: (String, BrowserScriptWorld, BrowserScriptGesture) async throws -> BrowserJSValue

    /// The App supplies registry lookups and engine operations, without importing its UI engine here.
    /// `identity` returns the engine page object; replacements invalidate an in-flight export.
    public init<Model: AnyObject, Page>(model: Model?, currentModel: @escaping () -> Model?,
        page: @escaping (Model) -> Page?, identity: @escaping (Page) -> AnyObject,
        snapshot: @escaping (Model, Page) -> Snapshot,
        readCookies: @escaping (Page) async throws -> [BrowserCookie],
        evaluate: @escaping (Page, String, BrowserScriptWorld, BrowserScriptGesture) async throws -> BrowserJSValue,
        settle: Duration = MobileSiteDataExporter.loadSettle) throws {
        guard let model, let source = page(model) else { throw MobileSiteDataExportError.unavailable }
        let sourceIdentity = identity(source)
        self.snapshot = { snapshot(model, source) }
        self.loads = LoadWatch { snapshot(model, source).isLoading }
        self.settle = settle
        self.isCurrent = {
            guard currentModel() === model, let currentPage = page(model) else { return false }
            return identity(currentPage) === sourceIdentity
        }
        self.readCookies = { try await readCookies(source) }
        self.evaluate = { try await evaluate(source, $0, $1, $2) }
    }

    public func read(_ request: MobileHostSiteDataRequest) async throws -> MobileHostSiteData {
        // A page still loading is read once its load ends (another load may follow, as a redirect's
        // does), up to `settle`; one that still loads then is refused below, as before.
        let end = ContinuousClock.now + settle
        while loads.isLoading(), ContinuousClock.now < end {
            try Task.checkCancellation()
            let loads = loads
            await ObservationDeadline(owner: "MobileSiteDataExporter.load").until({ !loads.isLoading() }, limit: end - .now)
        }
        let initial = snapshot()
        // Incognito pages stay hidden from other devices. The Agents profile is the person's too and goes like any
        // other (T45, Aziz 2026-12-06: "everything should be allowed by default").
        guard !initial.incognito else { throw MobileSiteDataExportError.privateProfile }
        func checkPage() throws {
            guard isCurrent(), snapshot() == initial, initial.url == request.url, !initial.isLoading else {
                throw MobileSiteDataExportError.pageChanged
            }
        }
        try Task.checkCancellation()
        try checkPage()
        let cookies = try await readCookies()
        try Task.checkCancellation()
        try checkPage()
        // An isolated world prevents the page replacing Storage/JSON getters. No activation
        // is granted. Limits are checked before the result crosses the engine bridge; Rust
        // also checks the combined cookie/storage payload before handing it to the phone.
        let result = try await evaluate(Self.storageScript, .isolated, .cmux)
        try Task.checkCancellation()
        try checkPage()
        guard case .object(let object) = result,
              object["url"]?.stringValue == request.url,
              let origin = object["origin"]?.stringValue,
              case .array(let rawItems)? = object["items"] else { throw MobileSiteDataExportError.unavailable }
        var items: [[String]] = []
        for item in rawItems {
            guard case .array(let pair) = item, pair.count == 2,
                  let key = pair[0].stringValue, let value = pair[1].stringValue else {
                throw MobileSiteDataExportError.unavailable
            }
            items.append([key, value])
        }
        // The engine API reads a profile jar. Keep unrelated sites out of hostd's bounded
        // control line; Rust independently applies its authoritative site filter again.
        let siteCookies = cookies.filter {
            let domain = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return domain == request.site || domain.hasSuffix("." + request.site)
        }
        return try MobileHostSiteData(profileID: initial.profileID, agentsProfile: initial.agentsProfile,
            incognito: initial.incognito, cookies: siteCookies.map { cookie in
                let expiresMS: Int64?
                if let expiry = cookie.expires {
                    guard let milliseconds = Int64(exactly: (expiry.timeIntervalSince1970 * 1000).rounded(.towardZero)) else {
                        throw MobileSiteDataExportError.unavailable
                    }
                    expiresMS = milliseconds
                } else { expiresMS = nil }
                return MobileHostSiteData.Cookie(name: cookie.name, value: cookie.value, domain: cookie.domain,
                    path: cookie.path, expiresMS: expiresMS,
                    secure: cookie.secure, httpOnly: cookie.httpOnly, sameSite: cookie.sameSite)
            }, localStorage: [.init(origin: origin, items: items)])
    }

    private static let storageScript = #"""
    (() => {
      const storage = window.localStorage;
      if (storage.length > 1000) throw new Error('site data too large');
      const items = [];
      let bytes = 0;
      const encoder = new TextEncoder();
      for (let i = 0; i < storage.length; i++) {
        const key = storage.key(i);
        const value = storage.getItem(key);
        if (key === null || value === null) continue;
        bytes += encoder.encode(key).length + encoder.encode(value).length;
        if (bytes > 2097152) throw new Error('site data too large');
        items.push([key, value]);
      }
      return {url: location.href, origin: location.origin, items};
    })()
    """#
}

/// The page's loading state, read from the main actor: the read's wait observes it (`ObservationDeadline`).
@MainActor
private final class LoadWatch {
    let isLoading: () -> Bool

    init(_ isLoading: @escaping () -> Bool) {
        self.isLoading = isLoading
    }
}

public enum MobileSiteDataExportError: Error, Equatable {
    case unavailable
    case privateProfile
    case pageChanged
}
