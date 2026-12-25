public import CmuxNextDaemon
public import CmuxNextPages
public import CmuxNextSettings
import Foundation

/// Settings > Extensions: the settings each installed extension's manifest declares. `list` is the
/// daemon's `apps.settings.list` (every app with settings, its schema and the values it runs with)
/// and `set {app, values}` is `apps.settings.set`, sent as `apps-store` on the app's own connection.
/// The daemon owns the values: it checks a change against the manifest, stores it with the install
/// record and hands it to the running extension at once. `set` runs only on the person's own click
/// or key. `changed` tells the page to list again after the installed extensions change (an install,
/// a removal, a hide, or a manifest saved and hot reloaded: the daemon's `apps-changed`), so a schema
/// edited while Settings is open shows without reopening it. Thin: route only.
@MainActor
public final class ExtensionSettingsPageRoute: PageProvider {
    public nonisolated static let prefix = "cmux.settings.extensions."

    public nonisolated static let changedStream = prefix + "changed"

    private let connection: @MainActor () -> DaemonConnection?
    private var changedListeners: [UUID: @MainActor (CmuxNextSettings.JSONValue) -> Void] = [:]

    /// `apps`: the client whose `.changed` (the daemon's `apps-changed`) fires the `changed` stream.
    public init(apps: AppsClient? = nil, connection: @escaping @MainActor () -> DaemonConnection?) {
        self.connection = connection
        apps?.observeEvents(owner: self) { [weak self] event in
            if case .changed = event { self?.appsChanged() }
        }
    }

    /// The installed extensions changed (the apps client's `.changed`): every open Settings page lists again.
    public func appsChanged() {
        for listener in changedListeners.values { listener(.null) }
    }

    public func pageDidClose() {
        changedListeners.removeAll()
    }

    public func subscribe(_ stream: String, filter: CmuxNextSettings.JSONValue, context: PageCallContext,
                          onEvent: @escaping @MainActor (CmuxNextSettings.JSONValue) -> Void) async throws -> PageSubscription {
        guard context.page == PageDescriptor.settings.id, stream == Self.changedStream else { throw PageError.unknownOp(stream) }
        let id = UUID()
        changedListeners[id] = onEvent
        return PageSubscription { [weak self] in self?.changedListeners.removeValue(forKey: id) }
    }

    public func call(_ op: String, params: CmuxNextSettings.JSONValue, context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        guard context.page == PageDescriptor.settings.id else { throw PageError.unknownOp(op) }
        let request: AppsStoreRequest
        switch op {
        case Self.prefix + "list":
            request = AppsStoreRequest(op: "apps.settings.list")
        case Self.prefix + "set":
            guard context.userGesture else {
                throw PageError(code: "cmux.settings.user_only", message: "only you can change an extension's settings")
            }
            guard let app = params["app"]?.stringValue, let values = params["values"], values.objectValue != nil,
                  let key = params["idempotency_key"]?.stringValue ?? context.opid else {
                throw PageError.invalidParams("app, values and idempotency_key are required")
            }
            let args = Self.daemonParams([
                "app": .string(app), "values": values, "idempotency_key": .string(key),
            ])
            request = AppsStoreRequest(op: "apps.settings.set", args: .object(args))
        default:
            throw PageError.unknownOp(op)
        }
        guard let connection = connection() else { throw PageError.closed }
        do {
            return Self.pageValue(try await connection.request(request))
        } catch let error as DaemonError {
            throw Self.pageError(error)
        }
    }

    private static func daemonParams(_ members: [String: CmuxNextSettings.JSONValue]) -> [String: CmuxNextDaemon.JSONValue] {
        members.mapValues(toDaemon)
    }

    private static func toDaemon(_ v: CmuxNextSettings.JSONValue) -> CmuxNextDaemon.JSONValue {
        switch v {
        case .null: .null
        case .bool(let b): .bool(b)
        case .number(let n): .number(n)
        case .string(let s): .string(s)
        case .array(let a): .array(a.map(toDaemon))
        case .object(let o): .object(o.mapValues(toDaemon))
        }
    }

    private static func pageValue(_ v: CmuxNextDaemon.JSONValue) -> CmuxNextSettings.JSONValue {
        switch v {
        case .null: .null
        case .bool(let b): .bool(b)
        case .number(let n): .number(n)
        case .string(let s): .string(s)
        case .array(let a): .array(a.map(pageValue))
        case .object(let o): .object(o.mapValues(pageValue))
        }
    }

    private static func pageError(_ error: DaemonError) -> PageError {
        switch error {
        case .command(_, let message, let code, let details, let retryable):
            let pageCode = code.map { $0.hasPrefix("cmux.") ? $0 : "cmux." + $0 } ?? "cmux.daemon.failed"
            return PageError(code: pageCode, message: message, retryable: retryable ?? false, details: details.map(pageValue))
        case .notConnected, .connectionClosed, .daemonShutdown:
            return PageError(code: "cmux.protocol.closed", message: error.description, retryable: true)
        case .timedOut:
            return PageError(code: "cmux.protocol.timeout", message: error.description, retryable: true)
        default:
            return PageError(code: "cmux.daemon.failed", message: error.description)
        }
    }
}
