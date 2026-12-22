import Foundation

/// What one scope of storage takes (PROTOCOL.md, "Instances and storage"). cmux refuses a write past them; the SDK
/// refuses it first, so one large value never undoes others saved with it.
public struct RemoteLayerStorageLimits {
    public init() {}
    /// Bytes of one key (UTF-8), at least 1.
    public static let key = 256
    /// Bytes of one value, as JSON.
    public static let value = 64 * 1024
    /// Bytes of all keys and values of one tab.
    public static let instance = 256 * 1024
    /// Bytes of all keys and values a helper's tabs share.
    public static let shared = 1024 * 1024
}

extension RemoteLayerMessage {
    /// Whose values they are: one tab's (``instance``), or every tab's of the helper (``shared``).
    public enum StorageScope: String, Codable, Sendable, CaseIterable {
        case instance, shared
    }

    /// Everything a scope holds, as cmux opens it.
    ///
    /// `directory`: a folder of the scope's own for larger data, already made. `persistent` false: nothing is kept
    /// (`values` is empty, there is no folder, and cmux answers a write as refused); `reason` then says why: `preview`
    /// (a new build the person has not chosen to use), `no_instance` (the tab has no lasting identity) or `unavailable`.
    public struct StorageContents: Codable, Equatable, Sendable {
        public var values: [String: RemoteLayerJSON]
        public var directory: String?
        public var persistent: Bool
        public var reason: String?
        public init(values: [String: RemoteLayerJSON] = [:], directory: String? = nil, persistent: Bool = true, reason: String? = nil) {
            self.values = values
            self.directory = directory
            self.persistent = persistent
            self.reason = reason
        }
    }

    /// `storage`: the shared scope, before the first `surface.open`; and for a version 1 helper, which gets no
    /// `surface.open`, also its one pane's scope with its `instance` and `link`.
    public struct Storage: Codable, Equatable, Sendable {
        public var scope: StorageScope
        public var contents: StorageContents
        public var instance: String?
        public var link: String?
        public init(scope: StorageScope, contents: StorageContents, instance: String? = nil, link: String? = nil) {
            self.scope = scope
            self.contents = contents
            self.instance = instance
            self.link = link
        }
    }

    /// `storage.set`: the new value of each key, null to delete it; all are kept or none is. An instance's travels in
    /// its `surface.message` (bare from a version 1 helper).
    public struct StorageSet: Codable, Equatable, Sendable {
        public var id: UInt64
        public var scope: StorageScope
        public var changes: [String: RemoteLayerJSON]
        public init(id: UInt64, scope: StorageScope, changes: [String: RemoteLayerJSON]) {
            self.id = id
            self.scope = scope
            self.changes = changes
        }
    }

    /// `storage.result`: the answer to `storage.set` `id`. No `code`: kept. Else why not (`value_too_large`,
    /// `storage_full`, `key_invalid`, `not_open`, `not_persistent`, `storage_failed`), with a sentence for a person.
    public struct StorageResult: Codable, Equatable, Sendable {
        public var id: UInt64
        public var scope: StorageScope
        public var code: String?
        public var message: String?
        public init(id: UInt64, scope: StorageScope, code: String? = nil, message: String? = nil) {
            self.id = id
            self.scope = scope
            self.code = code
            self.message = message
        }
    }

    /// `storage.changed`: another process of the helper (or the tab's earlier one, as it quit) changed these keys; null:
    /// deleted.
    public struct StorageChanged: Codable, Equatable, Sendable {
        public var scope: StorageScope
        public var changes: [String: RemoteLayerJSON]
        public init(scope: StorageScope, changes: [String: RemoteLayerJSON]) {
            self.scope = scope
            self.changes = changes
        }
    }
}
