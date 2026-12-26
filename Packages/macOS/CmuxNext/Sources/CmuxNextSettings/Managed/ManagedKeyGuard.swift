import Foundation
public import CmuxNextCompat

/// A write to a key an MDM profile or the team policy manages.
public nonisolated struct SettingManaged: SettingsEditRefusal, CustomStringConvertible, Equatable {
    public var refusesEdit: Bool { true }
    public let key: String
    public let source: ManagedSource

    public init(key: String, source: ManagedSource) {
        self.key = key
        self.source = source
    }

    public var description: String {
        switch source {
        case .device: "\(key) is managed by your organization"
        case .team(let name): "\(key) is managed by \(name.isEmpty ? "your team" : name)"
        }
    }
}

/// The managed keys of the last settings load. `CmuxConfigFile` checks it on
/// every write, so the Settings window, palette actions and the control
/// socket's `settings.set` all refuse a managed key through one check.
public final nonisolated class ManagedKeyGuard: Sendable {
    private let state = Mutex<[[String]: (key: String, source: ManagedSource)]>([:])

    public init() {}

    /// Replaces the managed set (called by `SettingsController` after each load).
    public func update(_ managed: [String: ManagedSource]) {
        let byPath = Dictionary(managed.map { (CmuxConfigFile.keyPath(from: $0.key), (key: $0.key, source: $0.value)) }, uniquingKeysWith: { first, _ in first })
        state.withLock { $0 = byPath }
    }

    public var managedKeys: [String: ManagedSource] {
        state.withLock { Dictionary($0.values.map { ($0.key, $0.source) }, uniquingKeysWith: { first, _ in first }) }
    }

    /// Throws when setting `value` at `path` would change a managed key:
    /// the path is a managed key or inside one, or `value` (an object at an
    /// ancestor) contains a managed key.
    public func checkSet(_ value: JSONValue?, at path: [String]) throws {
        if let managed = Self.managed(from: SettingsRust.answer("managed.guard_set", request(path, value: value))) {
            throw managed
        }
    }

    /// Throws when removing `path` removes a managed key's own value. Removing
    /// an ancestor object is allowed (it only prunes the user's file; the
    /// managed value still applies from its layer).
    public func checkRemove(_ path: [String]) throws {
        if let managed = Self.managed(from: SettingsRust.answer("managed.guard_remove", request(path))) {
            throw managed
        }
    }

    private func request(_ path: [String], value: JSONValue? = nil) -> JSONValue {
        var result: [String: JSONValue] = ["managed": .object(state.withLock { managed in
            Dictionary(managed.values.map { ($0.key, $0.source.pageInfo) }, uniquingKeysWith: { first, _ in first })
        }), "path": .array(path.map(JSONValue.string))]
        if let value { result["value"] = value }
        return .object(result)
    }

    private static func managed(from reply: JSONValue) -> SettingManaged? {
        guard let key = reply["key"]?.stringValue, let source = reply["source"]?.stringValue else { return nil }
        switch source {
        case "team": return SettingManaged(key: key, source: .team(reply["team"]?.stringValue ?? ""))
        default: return SettingManaged(key: key, source: .device)
        }
    }
}
