public import Foundation

/// The toast kinds the person hid with Don't Show Again (``CmuxToast/kind``), kept in `defaults` so the
/// choice lasts across launches. Settings > Notifications > Show Hidden Toasts Again empties it
/// (``showAll()``).
///
/// The shared ``CmuxToastCenter`` keeps one over `UserDefaults.standard`; tests pass a suite of their own.
///
/// ```swift
/// let store = CmuxToastNeverShowStore(defaults: .standard)
/// store.hide("terminal.selectionHint")
/// store.isHidden("terminal.selectionHint") // true, also after a relaunch
/// ```
@MainActor
public final class CmuxToastNeverShowStore {
    /// The defaults key that holds the hidden kinds, an array of strings.
    public static let defaultsKey = "cmux.toasts.neverShow"

    private let defaults: UserDefaults?
    /// The store as Rust keeps it (`NeverShowStore`): the hidden kinds, sorted.
    private var state: State

    private nonisolated struct State: Codable { var kinds: [String] }
    private nonisolated struct Request: Encodable {
        let store: State
        var kind = ""
    }
    private nonisolated struct Reply: Decodable {
        let store: State
        let persist: [String]?
    }

    /// - Parameter defaults: Where the hidden kinds persist; nil keeps them in memory only (a center
    ///   made before the app gives it its store, a headless run).
    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        state = State(kinds: Set(defaults?.stringArray(forKey: Self.defaultsKey) ?? []).sorted())
    }

    /// Whether toasts of `kind` are hidden.
    public func isHidden(_ kind: String) -> Bool {
        DesignCore.value("toast.neverShowIsHidden", Request(store: state, kind: kind), else: state.kinds.contains(kind))
    }

    /// The hidden kinds, sorted.
    public var hiddenKinds: [String] { state.kinds }

    /// Hides every toast of `kind` from now on.
    public func hide(_ kind: String) { apply("toast.neverShowHide", Request(store: state, kind: kind)) }

    /// Shows every hidden kind again.
    public func showAll() { apply("toast.neverShowAll", Request(store: state)) }

    /// Runs `op` and writes what changed: the sorted kinds, or no key once none is hidden.
    private func apply(_ op: String, _ request: Request) {
        let reply = DesignCore.value(op, request, else: Reply(store: state, persist: nil))
        let changed = reply.store.kinds != state.kinds
        state = reply.store
        if let kinds = reply.persist {
            defaults?.set(kinds, forKey: Self.defaultsKey)
        } else if changed {
            defaults?.removeObject(forKey: Self.defaultsKey)
        }
    }
}
