import Combine
public import CmuxRemoteLayerWire
public import SwiftUI

/// A SwiftUI view's value that cmux keeps with the tab it is in, as `@SceneStorage` does for a window:
///
/// ```swift
/// struct CounterView: View {
///     @CmuxStorage("count") private var count = 0                    // this tab's
///     @CmuxStorage("step", scope: .shared) private var step = 1      // every tab's of this helper
///
///     var body: some View { Button("Count \(count)") { count += step } }
/// }
/// ```
///
/// Two tabs of one helper each have their own `count`; closing one and reopening it, or opening its link, brings its
/// count back. It works in the views of ``RemoteLayerSurface/init(rootView:open:)``, and in any view given
/// ``SwiftUICore/View/cmuxStorage(of:shared:)``; elsewhere the value lives as long as the view.
///
/// The value is saved through ``RemoteLayerStorage``, whose limits and errors apply. A stored value of another shape
/// (an older version's) reads as the default and stays stored until it is written.
@MainActor
@propertyWrapper
public struct CmuxStorage<Value: Codable>: @preconcurrency DynamicProperty {
    @Environment(\.cmuxStorageScopes) private var scopes
    @StateObject private var follower = CmuxStorageFollower()
    private let key: String
    private let scope: RemoteLayerMessage.StorageScope
    private let defaultValue: Value

    public init(wrappedValue: Value, _ key: String, scope: RemoteLayerMessage.StorageScope = .instance) {
        defaultValue = wrappedValue
        self.key = key
        self.scope = scope
    }

    /// No value until one is set.
    public init<Wrapped>(_ key: String, scope: RemoteLayerMessage.StorageScope = .instance) where Value == Wrapped?, Wrapped: Codable {
        self.init(wrappedValue: nil, key, scope: scope)
    }

    private var storage: RemoteLayerStorage {
        (scope == .shared ? scopes?.shared : scopes?.instance) ?? follower.fallback(scope)
    }

    public var wrappedValue: Value {
        get { storage.value(for: key) ?? defaultValue }
        nonmutating set { storage.set(newValue, for: key) }
    }

    public var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }

    public func update() { follower.follow(storage, key: key) }
}

/// Redraws the view when its one key changes, not for every key of the storage.
@MainActor
final class CmuxStorageFollower: ObservableObject {
    private weak var followed: RemoteLayerStorage?
    private var followedKey: String?
    private var fallback: [RemoteLayerMessage.StorageScope: RemoteLayerStorage] = [:]

    func follow(_ storage: RemoteLayerStorage, key: String) {
        guard followed !== storage || followedKey != key else { return }
        followed?.unobserve(self)
        (followed, followedKey) = (storage, key)
        storage.observe(self) { [weak self] keys in
            if keys.contains(key) { self?.objectWillChange.send() }
        }
    }

    /// Outside a pane (a preview, a window of the helper's own): in memory.
    func fallback(_ scope: RemoteLayerMessage.StorageScope) -> RemoteLayerStorage {
        if let made = fallback[scope] { return made }
        let made = RemoteLayerStorage(scope: scope)
        made.load(nil)
        fallback[scope] = made
        return made
    }
}

struct CmuxStorageScopes {
    let instance: RemoteLayerStorage
    let shared: RemoteLayerStorage
}

private struct CmuxStorageScopesKey: EnvironmentKey {
    static var defaultValue: CmuxStorageScopes? { nil }
}

extension EnvironmentValues {
    var cmuxStorageScopes: CmuxStorageScopes? {
        get { self[CmuxStorageScopesKey.self] }
        set { self[CmuxStorageScopesKey.self] = newValue }
    }
}

extension View {
    /// The storage ``CmuxStorage`` uses in this view: a tab's (``RemoteLayerSurface/storage``) and its helper's
    /// (``RemoteLayerHelper/storage``). Only for a view hosted by hand; ``RemoteLayerSurface/init(rootView:open:)`` sets it.
    public func cmuxStorage(of instance: RemoteLayerStorage, shared: RemoteLayerStorage) -> some View {
        environment(\.cmuxStorageScopes, CmuxStorageScopes(instance: instance, shared: shared))
    }
}
