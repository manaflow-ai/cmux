public import Combine
public import CmuxRemoteLayerWire
public import Foundation

/// What cmux keeps for the helper: JSON values by key, and a folder for larger data. ``RemoteLayerSurface/storage`` is
/// one tab's, and comes back with it: after the helper restarts or crashes, after cmux relaunches, and when the person
/// reopens the closed tab or opens its link. ``RemoteLayerHelper/storage`` is shared by all the helper's tabs.
///
/// ```swift
/// let count = surface.storage["count"]?.intValue ?? 0
/// surface.storage["count"] = .number(Double(count + 1))
/// surface.storage.set(document, for: "document")   // any Codable value
/// ```
///
/// In SwiftUI, ``CmuxStorage`` does this for a view's property.
///
/// Reads and writes are local and immediate. Writes go to cmux together at the end of the run loop's turn, all or
/// none, and what is not sent yet goes when cmux ends the helper; one refused is undone and told to ``onError``. A value
/// is at most 64 KiB of JSON, a tab's together 256 KiB and the shared ones 1 MiB (``capacity``): keep
/// images, databases and other large data in ``directory``.
///
/// Without a cmux that keeps it (``isPersistent`` false: an older cmux, a new build in Preview) everything works in
/// memory and is gone with the process.
@MainActor
public final class RemoteLayerStorage: ObservableObject {
    /// Bytes of one key (UTF-8), at least 1. cmux refuses a write past its limits; this refuses it first, so one large
    /// value never undoes others saved with it.
    public static let maxKeyBytes = 256
    /// Bytes of one value, as JSON.
    public static let maxValueBytes = 64 * 1024
    /// Bytes of all keys and values here.
    public var capacity: Int { (scope == .shared ? 1024 : 256) * 1024 }

    public let scope: RemoteLayerMessage.StorageScope
    /// Whether cmux keeps what is saved here. False until cmux said what the scope holds.
    public private(set) var isPersistent = false
    /// cmux said what the scope holds. A view made before that (``RemoteLayerHelper/init(name:view:)`` makes its one
    /// before cmux connects) hears it by ``observe(_:_:)``.
    public private(set) var isLoaded = false
    /// Why nothing is kept, when it is not: `preview`, `no_instance`, `incognito` or `unavailable`.
    public private(set) var temporaryReason: String?
    /// A write was refused, and undone. `code`: `value_too_large`, `storage_full`, `key_invalid`, `value_invalid`, or
    /// cmux's own.
    public var onError: ((CmuxError) -> Void)?

    /// What the app sees: `kept`, then what is on its way.
    private var values: [String: CmuxJSON] = [:]
    /// What cmux holds, by its last word.
    private var kept: [String: CmuxJSON] = [:]
    /// Changes not sent yet, and those sent and not answered, oldest first. Null deletes.
    private var unsent: [String: CmuxJSON] = [:]
    private var sent: [(id: UInt64, changes: [String: CmuxJSON])] = []
    /// Changes made before cmux said what the scope holds, and while nothing keeps them. When cmux opens the scope,
    /// those of keys it holds no value for are saved; a value it holds wins, for the view changed its own without
    /// knowing it.
    private var unkept: [String: CmuxJSON] = [:]
    /// cmux said once what the scope holds.
    private var known = false
    private var lastID: UInt64 = 0
    /// One message at a time: what changes while one is on its way (a slider dragged) goes with its answer, newest only.
    private lazy var turnEnd = RemoteLayerTurnEnd { [weak self] in
        if let self, sent.isEmpty { flush() }
    }
    private var emit: ((RemoteLayerMessage) -> Void)?
    private var folder: URL?
    /// Bytes of each key and value in `values`, and their sum.
    private var sizes: [String: Int] = [:]
    private var used = 0
    private var observers: [Observer] = []
    /// The tab these values are of (a pane that connects to another tab starts from that tab's).
    private var owner: String?

    init(scope: RemoteLayerMessage.StorageScope) {
        self.scope = scope
    }

    // MARK: Values

    /// The value of `key`; nil when it has none. Setting nil deletes it.
    public subscript(key: String) -> CmuxJSON? {
        get { values[key] }
        set { put(newValue ?? .null, for: key) }
    }

    public var keys: Set<String> { Set(values.keys) }

    /// The value of `key` as a `Value`; nil when it has none, or one of another shape.
    public func value<Value: Decodable>(_ type: Value.Type = Value.self, for key: String) -> Value? {
        guard let json = values[key], let data = Self.data(json) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Saves `value` for `key`; nil deletes it. Numbers are stored as JSON numbers: whole ones are exact up to 2^53.
    public func set<Value: Encodable>(_ value: Value?, for key: String) {
        guard let value else { return put(.null, for: key) }
        guard let data = try? JSONEncoder().encode(value), let json = CmuxJSON(json: data) else {
            return refuse("value_invalid", "the value of \(key) cannot be written as JSON")
        }
        put(json, for: key)
    }

    public func removeValue(for key: String) { put(.null, for: key) }

    /// A folder of this scope's own, made when first asked for: a database, images, anything past the limits. cmux
    /// removes it with the scope's values. A temporary folder while ``isPersistent`` is false.
    public var directory: URL {
        if let folder { return folder }
        let temporary = FileManager.default.temporaryDirectory.appending(path: "cmux-helper-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        folder = temporary
        return temporary
    }

    /// Sends what is not sent yet now, instead of at the end of the run loop's turn.
    public func flush() {
        turnEnd.cancel()
        guard isLoaded, !unsent.isEmpty else { return }
        guard isPersistent, let emit else {
            // Nothing keeps it: the value stays in memory.
            if !isPersistent {
                settle(unsent)
                unkept.merge(unsent) { _, new in new }
                unsent = [:]
            }
            return
        }
        lastID += 1
        sent.append((lastID, unsent))
        let set = RemoteLayerMessage.StorageSet(id: lastID, scope: scope, changes: unsent)
        unsent = [:]
        emit(.storageSet(set))
    }

    /// Sends what is left as cmux ends the helper. It is not sent again to the next cmux a listening helper meets: it
    /// is kept by then, and something newer may be too.
    func finish() {
        flush()
        for entry in sent { settle(entry.changes) }
        sent = []
    }

    private func put(_ value: CmuxJSON, for key: String) {
        guard (values[key] ?? .null) != value else { return }
        guard !key.isEmpty, key.utf8.count <= Self.maxKeyBytes else {
            return refuse("key_invalid", "a key is 1 to \(Self.maxKeyBytes) bytes")
        }
        var size = 0
        if !value.isNull {
            guard let bytes = Self.data(value)?.count else { return refuse("value_invalid", "the value of \(key) cannot be written as JSON") }
            guard bytes <= Self.maxValueBytes else {
                return refuse("value_too_large", "the value of \(key) is larger than 64 KiB; keep it in the storage's folder")
            }
            size = key.utf8.count + bytes
        }
        let old = sizes[key] ?? 0
        guard size <= old || used - old + size <= capacity else {
            return refuse("storage_full", "this storage is full (\(capacity / 1024) KiB); keep larger data in its folder")
        }
        objectWillChange.send()
        hold(value, for: key)
        if known { unsent[key] = value } else { unkept[key] = value }
        notify([key])
        turnEnd.schedule()
    }

    // MARK: cmux's side

    /// cmux connected: `emit` sends this scope's messages.
    func connect(_ emit: @escaping (RemoteLayerMessage) -> Void) { self.emit = emit }

    /// cmux went. What was not answered is sent again to the next one, before anything newer.
    func disconnect() {
        emit = nil
        var again: [String: CmuxJSON] = [:]
        for entry in sent { again.merge(entry.changes) { _, new in new } }
        unsent = again.merging(unsent) { _, new in new }
        sent = []
        isLoaded = false
        isPersistent = false
        folder = nil
    }

    /// What the scope holds. Nil: a cmux that keeps nothing for helpers. `owner`: the tab whose it is.
    func load(_ contents: RemoteLayerMessage.StorageContents?, owner: String? = nil) {
        let contents = contents ?? .init(persistent: false, reason: "unavailable")
        if let mine = self.owner, mine != owner { (unsent, kept, unkept) = ([:], [:], [:]) }  // another tab's
        self.owner = owner
        objectWillChange.send()
        (isLoaded, known) = (true, true)
        isPersistent = contents.persistent
        temporaryReason = contents.persistent ? nil : contents.reason ?? "unavailable"
        folder = contents.persistent ? contents.directory.map { URL(filePath: $0, directoryHint: .isDirectory) } : nil
        let before = values
        if contents.persistent {
            kept = contents.values
            for (key, value) in unkept where kept[key] == nil && unsent[key] == nil && !value.isNull { unsent[key] = value }
            unkept = [:]
        } else {
            settle(unkept)
        }
        (values, sizes, used) = ([:], [:], 0)
        for (key, value) in kept.merging(unsent, uniquingKeysWith: { _, new in new }) { hold(value, for: key) }
        flush()
        let changed = Set(before.keys).union(values.keys).filter { before[$0] != values[$0] }
        if !changed.isEmpty { notify(changed) }
    }

    /// Takes a message about this scope; false for any other.
    func handle(_ message: RemoteLayerMessage) -> Bool {
        switch message {
        case .storageResult(let result) where result.scope == scope: answered(result)
        case .storageChanged(let change) where change.scope == scope: changed(change.changes)
        default: return false
        }
        return true
    }

    private func answered(_ result: RemoteLayerMessage.StorageResult) {
        guard let index = sent.firstIndex(where: { $0.id == result.id }) else { return }
        let changes = sent.remove(at: index).changes
        if let code = result.code {
            // Back to what cmux holds, but for keys written again since.
            restore(changes.keys)
            onError?(CmuxError(code: code, message: result.message ?? code))
        } else {
            settle(changes)
        }
        if sent.isEmpty { flush() }
    }

    private func changed(_ changes: [String: CmuxJSON]) {
        settle(changes)
        restore(changes.keys)
    }

    /// `changes` are what cmux holds now.
    private func settle(_ changes: [String: CmuxJSON]) {
        for (key, value) in changes { kept[key] = value.isNull ? nil : value }
    }

    /// Each of `keys` with no newer change on its way shows what cmux holds.
    private func restore(_ keys: some Collection<String>) {
        let stale = keys.filter { key in
            unsent[key] == nil && !sent.contains { $0.changes[key] != nil } && values[key] != kept[key]
        }
        guard !stale.isEmpty else { return }
        objectWillChange.send()
        for key in stale { hold(kept[key] ?? .null, for: key) }
        notify(Set(stale))
    }

    private func hold(_ value: CmuxJSON, for key: String) {
        used -= sizes[key] ?? 0
        if value.isNull {
            values[key] = nil
            sizes[key] = nil
        } else {
            let size = key.utf8.count + (Self.data(value)?.count ?? 0)
            values[key] = value
            sizes[key] = size
            used += size
        }
    }

    private func refuse(_ code: String, _ message: String) {
        onError?(CmuxError(code: code, message: message))
    }

    private static func data(_ value: CmuxJSON) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try? encoder.encode(value)
    }

    // MARK: Observing

    private struct Observer {
        weak var object: AnyObject?
        let changed: @MainActor (Set<String>) -> Void
    }

    /// Calls `changed` with the keys whose values changed, while `object` lives: this process wrote them (another tab's
    /// view, for a shared value), they arrived from cmux, or a refused write was undone. ``CmuxStorage`` does this for a
    /// SwiftUI view.
    ///
    /// ```swift
    /// helper.storage.observe(view) { [weak view] keys in if keys.contains("theme") { view?.reloadTheme() } }
    /// ```
    public func observe(_ object: AnyObject, _ changed: @escaping @MainActor (_ keys: Set<String>) -> Void) {
        observers.append(Observer(object: object, changed: changed))
    }

    /// Ends what ``observe(_:_:)`` started for `object`.
    public func unobserve(_ object: AnyObject) { observers.removeAll { $0.object == nil || $0.object === object } }

    private func notify(_ keys: Set<String>) {
        if observers.contains(where: { $0.object == nil }) { observers.removeAll { $0.object == nil } }
        for observer in observers { observer.changed(keys) }
    }
}
