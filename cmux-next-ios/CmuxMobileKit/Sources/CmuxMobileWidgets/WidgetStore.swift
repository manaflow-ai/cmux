import Foundation
#if canImport(Security)
import Security
#endif

/// Where the app and the widget extension keep widgets, the data snapshot and pending asks.
///
/// Both read and write the shared Keychain group the notification extensions already use
/// (Info.plist `CmuxMobileKeychainGroup`): device builds are signed without an App Group
/// (project.yml `CMUX_MOBILE_APP_GROUP`), so a group container is not there to share, while a
/// Keychain access group is in every build's entitlements. Items are readable after the
/// first unlock, on this device only, so the widgets refresh on a locked phone.
public protocol WidgetBlobStore: Sendable {
    func read(_ key: String) -> Data?
    func write(_ key: String, _ data: Data?)
    func keys(prefix: String) -> [String]
}

public final class WidgetStore: Sendable {
    public static let specPrefix = "spec."
    static let snapshotKey = "snapshot"
    static let asksKey = "asks"
    static let orderKey = "order"

    let blobs: WidgetBlobStore

    public init(blobs: WidgetBlobStore) {
        self.blobs = blobs
    }

    /// The running build's store: the Keychain group from Info.plist, or memory when the
    /// build names none (tests, macOS).
    public static let shared: WidgetStore = {
        #if canImport(Security) && os(iOS)
        if let group = Bundle.main.object(forInfoDictionaryKey: "CmuxMobileKeychainGroup") as? String, !group.isEmpty {
            return WidgetStore(blobs: KeychainWidgetBlobStore(accessGroup: group))
        }
        #endif
        return WidgetStore(blobs: MemoryWidgetBlobStore())
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: Widgets

    /// Every widget, in the person's order (newest last when no order is kept).
    public func specs() -> [AgentWidgetSpec] {
        let all = blobs.keys(prefix: Self.specPrefix).compactMap { key -> AgentWidgetSpec? in
            guard let data = blobs.read(key) else { return nil }
            return try? Self.decoder.decode(AgentWidgetSpec.self, from: data)
        }
        let order = (blobs.read(Self.orderKey).flatMap { try? Self.decoder.decode([String].self, from: $0) }) ?? []
        return all.sorted { lhs, rhs in
            let l = order.firstIndex(of: lhs.id) ?? Int.max
            let r = order.firstIndex(of: rhs.id) ?? Int.max
            return l != r ? l < r : lhs.createdAt < rhs.createdAt
        }
    }

    public func spec(id: String) -> AgentWidgetSpec? {
        blobs.read(Self.specPrefix + id).flatMap { try? Self.decoder.decode(AgentWidgetSpec.self, from: $0) }
    }

    public func save(_ spec: AgentWidgetSpec) {
        guard let data = try? Self.encoder.encode(spec) else { return }
        blobs.write(Self.specPrefix + spec.id, data)
        var order = (blobs.read(Self.orderKey).flatMap { try? Self.decoder.decode([String].self, from: $0) }) ?? []
        if !order.contains(spec.id) {
            order.append(spec.id)
            blobs.write(Self.orderKey, try? Self.encoder.encode(order))
        }
    }

    public func delete(id: String) {
        blobs.write(Self.specPrefix + id, nil)
        var order = (blobs.read(Self.orderKey).flatMap { try? Self.decoder.decode([String].self, from: $0) }) ?? []
        order.removeAll { $0 == id }
        blobs.write(Self.orderKey, try? Self.encoder.encode(order))
    }

    public func move(ids: [String]) {
        blobs.write(Self.orderKey, try? Self.encoder.encode(ids))
    }

    // MARK: Snapshot

    public func snapshot() -> CmuxWidgetSnapshot {
        blobs.read(Self.snapshotKey).flatMap { try? Self.decoder.decode(CmuxWidgetSnapshot.self, from: $0) } ?? .empty
    }

    /// Writes the snapshot; keeps the answers the stored one has unless this one carries them.
    /// Returns whether anything a widget reads changed.
    @discardableResult
    public func write(snapshot: CmuxWidgetSnapshot) -> Bool {
        var next = snapshot
        let previous = self.snapshot()
        next.answers = previous.answers.merging(snapshot.answers) { _, new in new }
        var comparablePrevious = previous
        comparablePrevious.takenAt = next.takenAt
        guard comparablePrevious != next else { return false }
        blobs.write(Self.snapshotKey, try? Self.encoder.encode(next))
        // The app's own data is newer than any Mac slice taken before it (WidgetPushSync).
        var push = pushState()
        push.liveAt = next.takenAt
        setPushState(push)
        return true
    }

    /// Writes a snapshot the widget extension merged Mac slices into, with the state that
    /// says which slices it holds (WidgetPushSync). The app's `write(snapshot:)` stays the
    /// only writer of `liveAt`.
    func write(merged snapshot: CmuxWidgetSnapshot, push: WidgetPushState) {
        blobs.write(Self.snapshotKey, try? Self.encoder.encode(snapshot))
        setPushState(push)
    }

    public func record(answer: CmuxWidgetSnapshot.Answer, for prompt: String) {
        var snapshot = self.snapshot()
        snapshot.answers[prompt] = answer
        // Keep the 32 newest answers.
        if snapshot.answers.count > 32 {
            let keep = snapshot.answers.sorted { $0.value.at > $1.value.at }.prefix(32)
            snapshot.answers = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        blobs.write(Self.snapshotKey, try? Self.encoder.encode(snapshot))
    }

    // MARK: Widget push (PROTOCOL.md "Widget push")

    static let pushReadKeyKey = "push.read-key"
    static let pushEndpointKey = "push.endpoint"
    static let pushStateKey = "push.state"
    static let pushTokenKey = "push.widget-token"

    /// The 32-byte key the widget extension reads this phone's slices with, made the first time
    /// `create` asks. The Worker keeps only its SHA-256 (`readKeyHash`).
    public func pushReadKey(create: Bool) -> Data? {
        if let key = blobs.read(Self.pushReadKeyKey), key.count == WidgetPushReadKey.length { return key }
        guard create, let made = WidgetPushReadKey.generate() else { return nil }
        blobs.write(Self.pushReadKeyKey, made)
        return blobs.read(Self.pushReadKeyKey) == made ? made : nil
    }

    /// Where the extension fetches: written by the app once the Worker accepted the registration.
    public func pushEndpoint() -> WidgetPushEndpoint? {
        blobs.read(Self.pushEndpointKey).flatMap { try? Self.decoder.decode(WidgetPushEndpoint.self, from: $0) }
    }

    public func setPushEndpoint(_ endpoint: WidgetPushEndpoint?) {
        blobs.write(Self.pushEndpointKey, endpoint.flatMap { try? Self.encoder.encode($0) })
    }

    public func pushState() -> WidgetPushState {
        blobs.read(Self.pushStateKey).flatMap { try? Self.decoder.decode(WidgetPushState.self, from: $0) } ?? WidgetPushState()
    }

    func setPushState(_ state: WidgetPushState) {
        blobs.write(Self.pushStateKey, try? Self.encoder.encode(state))
    }

    /// The widget push token WidgetKit last gave the extension (hex), so the app can tell it changed.
    public func widgetPushToken() -> String? {
        blobs.read(Self.pushTokenKey).map { String(decoding: $0, as: UTF8.self) }
    }

    public func setWidgetPushToken(_ hex: String?) {
        blobs.write(Self.pushTokenKey, hex.map { Data($0.utf8) })
    }

    /// Sign-out: the extension stops fetching, and the next account gets a new read key.
    public func clearPush() {
        for key in [Self.pushReadKeyKey, Self.pushEndpointKey, Self.pushStateKey, Self.pushTokenKey] {
            blobs.write(key, nil)
        }
    }

    // MARK: Asks

    public func pendingAsks() -> [WidgetAskRequest] {
        blobs.read(Self.asksKey).flatMap { try? Self.decoder.decode([WidgetAskRequest].self, from: $0) } ?? []
    }

    /// Adds asks a render made, one per prompt, at most 12 waiting.
    public func enqueue(asks: [WidgetAskRequest]) {
        guard !asks.isEmpty else { return }
        var pending = pendingAsks()
        for ask in asks where !pending.contains(where: { $0.prompt == ask.prompt }) {
            pending.append(ask)
        }
        blobs.write(Self.asksKey, try? Self.encoder.encode(Array(pending.suffix(12))))
    }

    public func clearAsk(prompt: String) {
        var pending = pendingAsks()
        pending.removeAll { $0.prompt == prompt }
        blobs.write(Self.asksKey, try? Self.encoder.encode(pending))
    }
}

public final class MemoryWidgetBlobStore: WidgetBlobStore, @unchecked Sendable { // crash-allow: lock-guarded
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    public init() {}

    public func read(_ key: String) -> Data? { lock.withLock { items[key] } }
    public func write(_ key: String, _ data: Data?) { lock.withLock { items[key] = data } }
    public func keys(prefix: String) -> [String] { lock.withLock { items.keys.filter { $0.hasPrefix(prefix) }.sorted() } }
}

#if canImport(Security)
/// Generic-password items under one service in a shared access group.
public struct KeychainWidgetBlobStore: WidgetBlobStore {
    public static let service = "dev.cmux.mobile.widgets"
    public let accessGroup: String

    public init(accessGroup: String) {
        self.accessGroup = accessGroup
    }

    private func base(_ key: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let key { query[kSecAttrAccount as String] = key }
        return query
    }

    public func read(_ key: String) -> Data? {
        var query = base(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    public func write(_ key: String, _ data: Data?) {
        guard let data else {
            SecItemDelete(base(key) as CFDictionary)
            return
        }
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(base(key) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base(key)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    public func keys(prefix: String) -> [String] {
        var query = base()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]]
        else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0.hasPrefix(prefix) }.sorted()
    }
}
#endif
