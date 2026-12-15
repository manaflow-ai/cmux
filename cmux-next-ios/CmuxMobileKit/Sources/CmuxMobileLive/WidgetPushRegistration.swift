import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "widget-push")

/// This phone's widget push registration (PROTOCOL.md "Widget push",
/// `PUT /v1/devices/:id/widget-push`): the widget extension's WidgetKit push token and the
/// hash of the key the extension reads this phone's slices with, on the link device id, like
/// ``PushRegistration``. Sent once per launch, and again when the token, key or service
/// changes (the shell asks at each foreground). The shell supplies the WidgetKit side
/// (CmuxMobileShell `AgentWidgetsBridge`): this module does not link the widgets.
@MainActor
public final class WidgetPushRegistration {
    public static let shared = WidgetPushRegistration()

    /// What the shell reads from WidgetKit and the widget store.
    public struct Credentials: Equatable, Sendable {
        public var token: Data
        public var readKeyHash: String

        public init(token: Data, readKeyHash: String) {
            self.token = token
            self.readKeyHash = readKeyHash
        }
    }

    /// WidgetKit's current push token and the read key's hash; nil when the build has no
    /// widget push (no `aps-environment` on the extension, so WidgetKit gives no token).
    public var credentials: @MainActor () async -> Credentials? = { nil }
    /// The service accepted the registration: where the extension fetches from.
    public var registered: @MainActor (_ base: URL, _ deviceID: String, _ headers: [String: String]) -> Void = { _, _, _ in }
    /// Whether an earlier launch registered (the extension has an endpoint), so sign-out deletes it.
    public var registeredBefore: @MainActor () -> Bool = { false }
    /// Sign-out: the extension's endpoint and read key go.
    public var signedOut: @MainActor () -> Void = {}

    struct Registration: Equatable {
        let deviceID: String
        let token: String
        let environment: String
        let topic: String
        let readKeyHash: String
        let base: URL

        var key: String { [deviceID, token, environment, topic, readKeyHash, base.absoluteString].joined(separator: "|") }
    }

    private var api: LiveAPI?
    private var deviceID: String?
    /// What the service last accepted (or answered `widget_push.off` to) in this process.
    private(set) var sent: String?
    private(set) var task: Task<Void, Never>?
    private var taskID: UUID?
    /// A refresh asked for while one runs: it runs once more after.
    private var again = false
    private let topic: String?
    private let environment: String
    private let register: @MainActor (LiveAPI, Registration) async throws -> Void
    private let delete: @MainActor (LiveAPI, String) async throws -> Void

    init(topic: String? = Bundle.main.bundleIdentifier,
         environment: String = WidgetPushRegistration.extensionEnvironment,
         register: @escaping @MainActor (LiveAPI, Registration) async throws -> Void = { api, r in
             try await api.putWidgetPush(deviceID: r.deviceID, token: r.token, environment: r.environment, topic: r.topic,
                                         readKeyHash: r.readKeyHash)
         },
         delete: @escaping @MainActor (LiveAPI, String) async throws -> Void = { api, deviceID in
             try await api.deleteWidgetPush(deviceID: deviceID)
         }) {
        self.topic = topic
        self.environment = environment
        self.register = register
        self.delete = delete
    }

    /// The service and this phone's registered device id (after team registration).
    public func attach(api: LiveAPI, deviceID: String) {
        self.api = api
        self.deviceID = deviceID
        refresh()
    }

    /// Reads the token again and registers when anything changed (launch, foreground).
    public func refresh() {
        guard api != nil, deviceID != nil else { return }
        guard task == nil else {
            again = true
            return
        }
        let id = UUID()
        taskID = id
        task = Task { [weak self] in
            await self?.run(id: id)
        }
    }

    private func run(id: UUID) async {
        defer {
            if taskID == id {
                task = nil
                taskID = nil
            }
        }
        repeat {
            again = false
            await registerOnce()
        } while again && taskID == id && !Task.isCancelled
    }

    private func registerOnce() async {
        guard let api, let deviceID, let topic else { return }
        guard let credentials = await credentials() else { return }
        // Signed out or another account while WidgetKit answered.
        guard self.api?.baseURL == api.baseURL, self.deviceID == deviceID else { return }
        let registration = Registration(deviceID: deviceID, token: credentials.token.map { String(format: "%02x", $0) }.joined(),
                                        environment: environment, topic: topic, readKeyHash: credentials.readKeyHash,
                                        base: api.baseURL)
        guard registration.key != sent else { return }
        do {
            try await register(api, registration)
            guard self.deviceID == deviceID else { return }
            sent = registration.key
            registered(api.baseURL, deviceID, (try? api.buildSpace.headers()) ?? [:])
            log.info("widget push registered (\(registration.environment, privacy: .public))")
        } catch let failure as LiveAPI.Failure where failure.status == 404 && failure.code == "widget_push.off" {
            // The service has widget push off: nothing to do until the next launch.
            sent = registration.key
            log.info("widget push is off on this service")
        } catch {
            log.error("widget push register failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Sign-out: the service forgets the token and this phone's slices. Runs while the
    /// session is still valid, beside ``PushRegistration/unregister()``.
    public func unregister() async {
        let inFlight = task
        let oldAPI = api
        let oldDeviceID = deviceID
        let wasRegistered = sent != nil || registeredBefore()
        task?.cancel()
        task = nil
        taskID = nil
        again = false
        api = nil
        deviceID = nil
        sent = nil
        signedOut()
        guard wasRegistered, let oldAPI, let oldDeviceID else {
            await inFlight?.value
            return
        }
        let delete = self.delete
        // Unstructured, so the sign-out hook's bound never cancels the DELETE (as PushRegistration).
        let work = Task {
            let pinned: LiveAPI
            do {
                pinned = try await oldAPI.pinningToken()
            } catch {
                log.error("widget push unregister skipped: no access token")
                return
            }
            await inFlight?.value
            do {
                try await delete(pinned, oldDeviceID)
            } catch {
                log.error("widget push unregister failed: \(String(describing: error), privacy: .public)")
            }
        }
        await work.value
    }

    /// The APNs environment of the widget extension's signature (its token is the
    /// extension's, not the app's): a development profile that grants `aps-environment`
    /// says which; an App Store or TestFlight build carries no profile and is production.
    static let extensionEnvironment: String = {
        #if targetEnvironment(simulator)
        return "development"
        #else
        guard let url = Bundle.main.builtInPlugInsURL?.appending(path: "CmuxMobileWidgetExtension.appex/embedded.mobileprovision"),
              let data = try? Data(contentsOf: url) else { return "production" }
        return environment(profile: String(decoding: data, as: UTF8.self))
        #endif
    }()

    /// `production` when the profile text grants production APNs, else `development`.
    static func environment(profile text: String) -> String {
        guard let range = text.range(of: "<key>aps-environment</key>") else { return "development" }
        return text[range.upperBound...].prefix(80).contains("<string>production</string>") ? "production" : "development"
    }
}
