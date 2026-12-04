#if canImport(CmuxMobileLinkFFI)
import CmuxEgress
import CmuxMobileLinkFFI
import CmuxMobileModel
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "coming-soon")

/// The App Store pause before launch: while the remote flag
/// `ios-coming-soon-enabled-release` is on, the app shows Coming Soon instead of itself.
///
/// Off by default. The decision is Rust's (`coming_soon_shows`, cmux-mobile-link-ffi
/// `coming_soon.rs`): the last answer read wins until a new one arrives, an unreadable answer
/// changes nothing, a first launch with no network is off, the App Review demo account is
/// exempt, and a DEBUG or Demo build reads the remote flag only with the developer switch
/// `coming-soon` at `remote`. This type only fetches, stores the last answer and publishes it.
///
/// The flag comes from cmux.com's `POST /api/client-config`, the team's flag endpoint (PostHog
/// flags behind it, registry `web/app/lib/feature-flags.ts`). The request starts in
/// `CmuxMobileApp.init`, before the first frame; it never holds the launch past
/// ``launchDeadline``. The answer is stored, so the next cold launch (offline included) starts
/// from it at once, and a foreground after ``refreshInterval`` asks again.
@MainActor
@Observable
public final class ComingSoonGate {
    public static let shared = ComingSoonGate()

    /// How the gate reaches the network (tests pass a fake).
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// The developer switch (``DevSwitches``): `devswitch.coming-soon`, `off`, `on` or `remote`.
    nonisolated public static let switchName = "coming-soon"
    nonisolated public static var switchKey: String { DevSwitches.key(switchName) }

    /// The last answer an earlier launch read (`cmuxMobile.` keeps it through the classic cleanup).
    nonisolated public static let cacheKey = "cmuxMobile.comingSoon.flag"
    /// This install's random id: the flag service's distinct id (no account, no device id).
    nonisolated static let installIDKey = "cmuxMobile.comingSoon.installID"
    /// The flag endpoint.
    nonisolated public static let endpoint = URL(string: "https://cmux.com/api/client-config") ?? URL(fileURLWithPath: "/")
    /// The request's own timeout and the longest a first launch waits for it.
    nonisolated public static let launchDeadline: TimeInterval = 1.5
    /// A foreground asks again after this long.
    nonisolated public static let refreshInterval: TimeInterval = 5 * 60

    /// Whether this build reads the developer switch (DEBUG and Demo); release builds ignore it.
    #if DEBUG
    nonisolated public static let readsDevSwitch = true
    #else
    nonisolated public static let readsDevSwitch = false
    #endif

    /// This launch's answer; nil until one was read.
    public private(set) var fetched: Bool?
    /// The answer an earlier launch stored; nil on a first launch.
    public private(set) var cached: Bool?
    /// Whether launch may leave the launch mark: an answer is known (stored or read), this build
    /// does not fetch, or ``launchDeadline`` passed.
    public private(set) var isSettled = true

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let fetch: Fetch
    @ObservationIgnored private let endpoint: URL
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var lastAsked: Date?
    @ObservationIgnored private var inFlight: Task<Void, Never>?

    public init(
        defaults: UserDefaults = .standard,
        endpoint: URL = ComingSoonGate.launchEndpoint(),
        now: @escaping @Sendable () -> Date = { Date() },
        fetch: Fetch? = nil
    ) {
        self.defaults = defaults
        self.endpoint = endpoint
        self.now = now
        self.fetch = fetch ?? Self.urlSessionFetch
        cached = Self.storedBool(defaults.object(forKey: Self.cacheKey))
    }

    /// A stored answer: a Bool, or a launch argument's text (`-cmuxMobile.comingSoon.flag YES`).
    nonisolated static func storedBool(_ value: Any?) -> Bool? {
        switch value {
        case let flag as Bool: return flag
        case let text as String:
            switch text.lowercased() {
            case "yes", "true", "1": return true
            case "no", "false", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// The developer switch's stored value.
    public var devSwitch: String? { defaults.string(forKey: Self.switchKey) }

    /// Whether this build reads the remote flag now (Rust: `coming_soon_fetches`).
    public var fetches: Bool { comingSoonFetches(devSwitch: devSwitch, readsDevSwitch: Self.readsDevSwitch) }

    /// Whether the app shows Coming Soon now. `exempt`: the signed-in account is the App Review
    /// demo account. `devSwitch` is the switch as the caller observes it (`@AppStorage`).
    public func shows(exempt: Bool, devSwitch: String?) -> Bool {
        comingSoonShows(fetched: fetched, cached: cached, exempt: exempt,
                        devSwitch: devSwitch, readsDevSwitch: Self.readsDevSwitch)
    }

    /// Starts the launch fetch (`CmuxMobileApp.init`). A first launch (nothing stored) holds the
    /// launch mark until the answer or ``launchDeadline``, whichever comes first.
    public func start() {
        guard fetches else { return }
        if cached == nil {
            isSettled = false
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.launchDeadline))
                self?.settle(reason: "deadline")
            }
        }
        refresh()
    }

    /// Asks again when the last ask is older than ``refreshInterval`` (a foreground).
    public func refreshIfStale() {
        guard fetches else { return }
        if let lastAsked, now().timeIntervalSince(lastAsked) < Self.refreshInterval { return }
        refresh()
    }

    /// Asks the flag endpoint now; the answer applies when it arrives.
    @discardableResult
    public func refresh() -> Task<Void, Never> {
        if let inFlight { return inFlight }
        lastAsked = now()
        let request = makeRequest()
        let fetch = fetch
        let task = Task { [weak self] in
            var answer: Bool?
            do {
                let (data, response) = try await fetch(request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    answer = comingSoonFlagFromConfig(body: String(decoding: data, as: UTF8.self))
                } else {
                    log.info("coming soon: flag endpoint answered \(status, privacy: .public)")
                }
            } catch {
                log.info("coming soon: flag endpoint unreachable (\(String(describing: type(of: error)), privacy: .public))")
            }
            self?.apply(answer)
        }
        inFlight = task
        return task
    }

    private func apply(_ answer: Bool?) {
        inFlight = nil
        if let answer {
            fetched = answer
            defaults.set(answer, forKey: Self.cacheKey)
            log.notice("coming soon: flag \(answer ? "on" : "off", privacy: .public)")
        }
        settle(reason: answer == nil ? "no answer" : "answer")
    }

    private func settle(reason: String) {
        guard !isSettled else { return }
        isSettled = true
        log.info("coming soon: launch settled (\(reason, privacy: .public))")
    }

    private func makeRequest() -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: Self.launchDeadline)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let info = Bundle.main.infoDictionary ?? [:]
        // Person properties scope the flag in the flag service (e.g. only the App Store bundle);
        // they are evaluated for this request and name no account or device.
        let body: [String: Any] = [
            "distinctId": installID(),
            "context": ["personProperties": [
                "platform": "ios",
                "bundle_id": Bundle.main.bundleIdentifier ?? "",
                "app_version": info["CFBundleShortVersionString"] as? String ?? "",
            ]],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func installID() -> String {
        if let id = defaults.string(forKey: Self.installIDKey) { return id }
        let id = "ios-" + UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.installIDKey)
        return id
    }

    /// The endpoint: cmux.com, or in a DEBUG build `CMUX_MOBILE_COMING_SOON_URL` (UI tests point
    /// it at an unreachable address to check an offline launch).
    public nonisolated static func launchEndpoint(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        #if DEBUG
        if let text = environment["CMUX_MOBILE_COMING_SOON_URL"], let url = URL(string: text) { return url }
        #endif
        return endpoint
    }

    private static let urlSessionFetch: Fetch = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        configuration.waitsForConnectivity = false
        let session = CmuxEgress.session(site: "CmuxMobileLive.ComingSoonGate", configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }
}
#endif
