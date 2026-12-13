import Foundation
import Observation

/// Which Macs the Workspaces list and Home show: every Mac in the team
/// (mixed, no per-Mac grouping) or one Mac. The toolbar's filter menu.
public enum MacScope: Hashable, Sendable {
    case all
    case mac(String)

    public var macID: String? {
        if case let .mac(id) = self { id } else { nil }
    }
}

/// The Mac filter Workspaces and Home share, remembered per team. A Mac that has
/// left the team (or was never in it) reads as All.
@MainActor
@Observable
public final class MacFilter {
    /// By team id; only teams this device has chosen a Mac for.
    private var scopes: [String: MacScope] = [:]
    /// By team id: a scope shown for now and never remembered (`show`).
    private var shown: [String: MacScope] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    public static let keyPrefix = "cmuxMobile.workspaces.macFilter."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ teamID: String) -> String { Self.keyPrefix + teamID }

    /// The stored scope for a team, resolved against its current Macs.
    public func scope(in team: Team?) -> MacScope {
        guard let team else { return .all }
        if let shown = shown[team.id] { return Self.resolve(shown, macs: team.macs) }
        let stored = scopes[team.id] ?? storedScope(team.id) ?? .all
        return Self.resolve(stored, macs: team.macs)
    }

    /// `devswitch.workspaces.scopeRead` at `once`: the stored choice is read from the defaults once
    /// and kept until the app's defaults change (`StoredMacScopes`). Each body pass of the
    /// Workspaces page and Home asks for the scope, and a read of a key that is not set goes to the
    /// preferences daemon when its other domains changed: a wait on the main thread, under a page
    /// that was not even on screen (2026-12-11, stall stacks at rest).
    static let readsOnce = RestFix.on(.workspacesScopeRead, "once", forced: "scope")

    /// How many times a stored choice was read from the defaults since launch (a bench's count).
    public nonisolated static var storedReads: Int { StoredMacScopes.shared.readCount }

    private func storedScope(_ teamID: String) -> MacScope? {
        guard Self.readsOnce else {
            StoredMacScopes.shared.noteRead()
            return defaults.string(forKey: key(teamID)).map(MacScope.mac)
        }
        return StoredMacScopes.shared.macID(key(teamID), in: defaults).map(MacScope.mac)
    }

    /// Shows `scope` for the team without remembering it (the stress bench's own Mac, which is
    /// gone at the next launch); nil goes back to the person's choice, which stays stored
    /// throughout. A choice the person makes meanwhile (`select`) ends it.
    public func show(_ scope: MacScope?, in teamID: String) {
        shown[teamID] = scope
    }

    public func select(_ scope: MacScope, in teamID: String) {
        shown[teamID] = nil
        scopes[teamID] = scope
        if let id = scope.macID {
            defaults.set(id, forKey: key(teamID))
        } else {
            defaults.removeObject(forKey: key(teamID))
        }
    }

    /// A Mac scope whose Mac is gone falls back to All Macs.
    public nonisolated static func resolve(_ scope: MacScope, macs: [MacDevice]) -> MacScope {
        guard let id = scope.macID else { return .all }
        return macs.contains { $0.id == id } ? scope : .all
    }
}

/// The Mac filter's stored choices, each read from the defaults once and kept until the app's
/// defaults change (any of them: every write, a removal at sign-out or a list reset included, posts
/// `UserDefaults.didChangeNotification`), so a filter made later, or another one, reads what the
/// last choice stored without a read of its own.
final class StoredMacScopes: @unchecked Sendable {
    static let shared = StoredMacScopes()
    private let lock = NSLock()
    /// By defaults and key; a key with nothing stored is kept too (`.some(nil)`).
    private var kept: [String: String?] = [:]
    private var watching = false

    func macID(_ key: String, in defaults: UserDefaults) -> String? {
        let name = "\(ObjectIdentifier(defaults).hashValue).\(key)"
        lock.lock()
        if let known = kept[name] {
            lock.unlock()
            return known
        }
        let watch = !watching
        watching = true
        lock.unlock()
        if watch {
            _ = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.forget()
            }
        }
        let read = defaults.string(forKey: key)
        lock.lock()
        kept[name] = .some(read)
        reads += 1
        lock.unlock()
        return read
    }

    /// Reads of the defaults for a stored choice since launch, either way of reading (a bench's count).
    private var reads = 0
    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    func noteRead() {
        lock.lock()
        reads += 1
        lock.unlock()
    }

    func forget() {
        lock.lock()
        kept = [:]
        lock.unlock()
    }
}

extension MacScope {
    /// The filter menu's Macs after All: online first, each group in team order.
    public static func menuOrder(_ macs: [MacDevice]) -> [MacDevice] {
        macs.filter(\.isOnline) + macs.filter { !$0.isOnline }
    }
}
