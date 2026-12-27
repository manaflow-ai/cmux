public import CMUXAuthCore
import CmuxNextCompat
public import Foundation

/// The build's Cloud, made by Rust from the bundled CLI's runtime selection (cmux-tui
/// `cmux-cloud-config::config`, op `cloud_config_from_selection`): the origins and Stack
/// credentials, the sign-in callback scheme and the token store's names. Swift only reads the
/// bundle and the process environment and keeps the answer.
public struct CloudConfiguration: Sendable, Equatable {
    private static let unavailableBundleID = "com.cmuxterm.app.cloud-unavailable"

    /// Placeholder used only by test/capture composition roots that construct services before
    /// the async runtime bootstrap. A real NEXT app never reaches CloudService with this value.
    /// Its token store is its own (Rust scopes it), so it never restores a real bundle's credentials.
    public static let unavailable = CloudConfiguration(
        backend: .localOnly(inertURL), apiBaseURL: inertURL, authWebOrigin: inertURL,
        stackBaseURL: inertURL, stackProjectID: "", stackPublishableClientKey: "",
        isProductionAuth: false, callbackScheme: "cmux", bundleID: unavailableBundleID, isDebugBuild: true,
        storage: CloudStartCore().call("cloud_config_storage_names", ["bundleId": unavailableBundleID], as: StorageNames.self)
            ?? .unanswered(unavailableBundleID))

    public enum Backend: Sendable, Equatable {
        /// A production selection returned by the backend.
        case production
        /// A non-production selection returned by the backend.
        case development(URL)
        /// A loopback origin selected for local development.
        case localOnly(URL)
    }

    /// The token store's names (Rust's `StorageNames`).
    public struct StorageNames: Sendable, Equatable, Codable {
        /// The Stack token Keychain service.
        public var keychainService: String
        /// The file-fallback token store's folder under the home folder.
        public var credentialsSubpath: [String]
        /// The suffix of every `cmux.auth.*` defaults key, when scoped.
        public var defaultsKeySuffix: String?

        /// Names no real build uses, for an FFI that did not answer.
        static func unanswered(_ bundleID: String) -> StorageNames {
            StorageNames(keychainService: "\(bundleID).auth.unanswered",
                         credentialsSubpath: ["Library", "Application Support", "cmux-next", bundleID, "unanswered"],
                         defaultsKeySuffix: "unanswered")
        }
    }

    /// The sign-in item the Team-signed production builds share (Rust's `SharedSession`): its Keychain
    /// service and the access group every query on it names.
    public struct SharedSession: Sendable, Equatable, Codable {
        public var keychainService: String
        public var accessGroup: String
    }

    /// A store an earlier version of this build used (Rust's `LegacyStore`).
    public struct LegacyStore: Sendable, Equatable, Codable {
        public var keychainService: String
        public var credentialsSubpath: [String]
    }

    public var backend: Backend
    public var apiBaseURL: URL
    /// Origin of the web sign-in pages (`handler/native-sign-in`).
    public var authWebOrigin: URL
    public var stackBaseURL: URL
    public var stackProjectID: String
    public var stackPublishableClientKey: String
    public var isProductionAuth: Bool
    public var callbackScheme: String
    public var bundleID: String?
    public var isDebugBuild: Bool
    /// The bundled CLI's selection for this launch; nil only for ``unavailable``. Read-only: the token store's names
    /// are made from it, so another selection is another configuration (``selecting(_:)``).
    public private(set) var runtimeSelection: CloudRuntimeSelection?
    public var storage: StorageNames
    /// The namespaced store a legacy default used before #36384, adopted once.
    public var namespacedLegacyStore: LegacyStore?
    /// The backend the sign-in screens name (Rust's `backend_label`, op `cloud_config_backend_label`):
    /// cmux.com on production, the development backend's host, or a local backend's `host:port`. Nil for
    /// ``unavailable``, which signs in nowhere.
    public private(set) var backendLabel: BackendLabel?
    /// The build's cloud data space, made with the configuration from the bundle's identity (``dataSpace(of:)``):
    /// a tagged dev build sends `X-Cmux-Build-Space: dev:<slug>`, nightly, RC and release send no header, and a DEV
    /// build with no usable tag is misconfigured: every client of this configuration's origins refuses its calls
    /// (``CMUXBuildSpaceError``) rather than reach nightly's data. Every client adds it to each request and upgrade.
    public var buildSpace: CMUXBuildSpaceState = .nightly
    /// The session this build shares with the other Team-signed production builds; nil for every other build.
    public var sharedSession: SharedSession?

    /// The Stack token Keychain service.
    public var keychainService: String { storage.keychainService }

    /// The file-fallback token store directory, under the launch's state root when it has one (as Rust's
    /// `Resolver` puts the selection there).
    public var credentialsDirectory: URL {
        credentialsDirectory(homeDirectory: NextSupport.currentStateRoot ?? FileManager.default.homeDirectoryForCurrentUser)
    }

    func credentialsDirectory(homeDirectory: URL) -> URL {
        Self.directory(storage.credentialsSubpath, under: homeDirectory)
    }

    /// The namespaced store's Keychain service and folder under `homeDirectory`; nil when there is none.
    func namespacedLegacyStorage(homeDirectory: URL) -> (keychainService: String, credentialsDirectory: URL)? {
        namespacedLegacyStore.map { ($0.keychainService, Self.directory($0.credentialsSubpath, under: homeDirectory)) }
    }

    func authDefaultsKey(_ key: String) -> String {
        storage.defaultsKeySuffix.map { "\(key).\($0)" } ?? key
    }

    private static func directory(_ subpath: [String], under home: URL) -> URL {
        subpath.reduce(home) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    /// `<scheme>://auth-callback`. `/dev/null` stands in for a hand-built
    /// configuration with one that does not.
    public var callbackURL: URL { URL(string: "\(callbackScheme)://auth-callback") ?? Self.inertURL }

    /// Whether `url` is exactly this configuration's callback: its scheme, the host `auth-callback` and nothing else
    /// before the query.
    func isExactCallback(_ url: URL) -> Bool {
        url.scheme?.lowercased() == callbackScheme.lowercased() && url.host == "auth-callback" && ["", "/"].contains(url.path)
            && url.port == nil && url.user == nil && url.password == nil
    }

    /// Whether macOS gives this configuration's callback to this app: its Info.plist registers the scheme. A side copy
    /// signs in with the scheme of the build it was made from and registers another one, so its sign-in page never opens
    /// in the default browser: the answer would go to another app.
    func callbackComesBack(info: [String: Any]? = Bundle.main.infoDictionary) -> Bool {
        let types = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        return types.contains { type in
            (type["CFBundleURLSchemes"] as? [String] ?? []).contains { $0.lowercased() == callbackScheme.lowercased() }
        }
    }

    /// Stands in where a literal URL failed to parse.
    static let inertURL = URL(fileURLWithPath: "/dev/null")

    /// Creates the NEXT configuration from Rust's validated client-config response.
    /// Bundle metadata controls only the native callback, never backend origins or Stack keys.
    public static func from(selection: CloudRuntimeSelection, bundle: Bundle = .main,
                            isDebugBuild: Bool) -> CloudConfiguration {
        from(selection: selection, bundleID: bundle.bundleIdentifier,
             bundled: bundle.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String] ?? [:],
             process: ProcessInfo.processInfo.environment, isDebugBuild: isDebugBuild)
    }

    /// The configuration Rust makes of `selection` for this bundle; ``unavailable`` when the FFI does not answer.
    public static func from(selection: CloudRuntimeSelection, bundleID: String?,
                            bundled: [String: String], process: [String: String],
                            isDebugBuild: Bool) -> CloudConfiguration {
        struct Request: Encodable {
            var selection: CloudRuntimeSelection, bundleId: String?, bundled: [String: String], process: [String: String]
            var isDebugBuild: Bool
        }
        struct Made: Decodable {
            struct Kind: Decodable { var kind: String, url: URL? }
            var backend: Kind, apiBaseUrl: URL, authWebOrigin: URL, stackBaseUrl: URL, stackProjectId: String
            var stackPublishableClientKey: String, isProductionAuth: Bool, callbackScheme: String, bundleId: String
            var isDebugBuild: Bool, storage: StorageNames, namespacedLegacyStore: LegacyStore?
            var sharedSession: SharedSession?
        }
        let request = Request(selection: selection, bundleId: bundleID, bundled: bundled, process: process, isDebugBuild: isDebugBuild)
        guard let made = CloudStartCore().call("cloud_config_from_selection", request, as: Made.self) else { return .unavailable }
        let backend: Backend = switch (made.backend.kind, made.backend.url) {
        case ("development", let url?): .development(url)
        case ("localOnly", let url?): .localOnly(url)
        default: .production
        }
        var configuration = CloudConfiguration(
            backend: backend, apiBaseURL: made.apiBaseUrl, authWebOrigin: made.authWebOrigin,
            stackBaseURL: made.stackBaseUrl, stackProjectID: made.stackProjectId,
            stackPublishableClientKey: made.stackPublishableClientKey, isProductionAuth: made.isProductionAuth,
            callbackScheme: made.callbackScheme, bundleID: made.bundleId, isDebugBuild: made.isDebugBuild,
            runtimeSelection: selection, storage: made.storage, namespacedLegacyStore: made.namespacedLegacyStore,
            backendLabel: backendLabel(of: backend), sharedSession: made.sharedSession)
        // A tagged dev build asks every cloud backend for its own data space; nightly and stable send nothing.
        configuration.buildSpace = dataSpace(of: BuildIdentity(bundleID: bundleID, bundledTag: bundled["CMUX_TAG"]))
        return configuration
    }

    /// The cloud data space of `build`: its dev tag's space; none for nightly, RC and release; misconfigured for a
    /// DEV build (``BuildIdentity/needsBuildSpace``) with no usable tag.
    static func dataSpace(of build: BuildIdentity) -> CMUXBuildSpaceState {
        CMUXBuildSpaceState(devBuild: build.needsBuildSpace, devTag: build.devTag)
    }

    /// This build's configuration for another selection, everything Rust makes of it made again (the callback
    /// scheme, which reads the bundle and the launch, is kept).
    public func selecting(_ selection: CloudRuntimeSelection) -> CloudConfiguration {
        var made = Self.from(selection: selection, bundleID: bundleID, bundled: [:], process: [:], isDebugBuild: isDebugBuild)
        made.callbackScheme = callbackScheme
        made.buildSpace = buildSpace
        return made
    }

    /// The selected backend's API origin. Rust has already validated and
    /// allowlisted this value before constructing the native configuration.
    public func ownerAPIBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        runtimeSelection?.apiOrigin ?? apiBaseURL
    }

    /// The selected backend's platform origin (machine state pushes, the carrier dial). Runtime
    /// client configuration is authoritative; the API origin is the safe
    /// fallback for legacy fixtures without a runtime selection.
    public func relayAPIBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        runtimeSelection?.platformOrigin ?? apiBaseURL
    }

    /// The origin of cmux-platform's workspace routes (`/v1/workspaces/{workspace}/…`: fork runs, a
    /// Cloud chat's turn checkpoints): the platform origin. The API Worker (``ownerAPIBaseURL(environment:)``)
    /// forwards only its listed machine paths to the platform and answers 404 for these, so a call
    /// sent there fails before it reaches the platform (cmux#56531: every Cloud chat's Try another
    /// approach said "Couldn't fork this chat").
    public func workspaceAPIBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        relayAPIBaseURL(environment: environment)
    }

    /// The selected backend's share API origin. The daemon may name the room's
    /// origin directly; native code never infers it from build kind.
    public func shareAPIBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        runtimeSelection?.shareApiOrigin ?? apiBaseURL
    }

    /// Whether a guest link's owner token may come from `api`, the API the daemon's share room names:
    /// only the selected backend's share API.
    public func acceptsShareAPI(_ api: URL) -> Bool {
        api == shareAPIBaseURL()
    }

    /// What the sign-in screens say this build signs in to (Rust's `BackendLabel`).
    public struct BackendLabel: Sendable, Equatable, Codable {
        /// `production`, `development` or `local`.
        public var kind: String
        /// "cmux.com", "Development backend" or "Local backend" (the app localizes it by ``kind``).
        public var title: String
        /// A development backend's host, a local backend's `host:port`; nil on production.
        public var detail: String?

        public init(kind: String, title: String, detail: String?) {
            self.kind = kind
            self.title = title
            self.detail = detail
        }
    }

    /// Rust's label of `backend` (op `cloud_config_backend_label`); nil when the FFI does not answer.
    static func backendLabel(of backend: Backend) -> BackendLabel? {
        struct Wire: Encodable { var kind: String, url: String? }
        struct Request: Encodable { var backend: Wire }
        let wire: Wire = switch backend {
        case .production: Wire(kind: "production", url: nil)
        case let .development(url): Wire(kind: "development", url: url.absoluteString)
        case let .localOnly(url): Wire(kind: "localOnly", url: url.absoluteString)
        }
        return CloudStartCore().call("cloud_config_backend_label", Request(backend: wire), as: BackendLabel.self)
    }

    /// Hosted sign-in entry (Rust's `sign_in_url`): `handler/native-sign-in` wraps Stack sign-in and
    /// returns to `<scheme>://auth-callback` through `handler/after-sign-in`.
    public func signInURL(callbackState: String?) -> URL {
        struct Request: Encodable { var authWebOrigin: String, callbackScheme: String, state: String? }
        struct Reply: Decodable { var url: String }
        let request = Request(authWebOrigin: authWebOrigin.absoluteString, callbackScheme: callbackScheme, state: callbackState)
        let entryPage = authWebOrigin.appendingPathComponent("handler/native-sign-in")
        return CloudStartCore().call("cloud_config_sign_in_url", request, as: Reply.self).flatMap { URL(string: $0.url) } ?? entryPage
    }
}
