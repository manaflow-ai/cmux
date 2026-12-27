public import Observation

/// What a menu lists, kept still while the state it is worked out from churns.
///
/// A menu rebuilt while it is open moves its rows under the finger and can drop the tap: the person
/// "chases" the option (Aziz, 2026-12-18). It happens whenever a menu's content, or a view around it
/// that SwiftUI re-runs or re-hosts (a toolbar's items are re-hosted on each run of the view that
/// declares them, whatever their `Equatable`), reads state that changes while the menu is open: a
/// Mac's workspaces with agents at work (their activity, and so the order of the recent folders,
/// moves several times a second), agent status, a ticking clock, connection state.
///
/// The menu reads a `MenuSnapshot` instead of that state. A reader (``MenuSnapshotReader``, or
/// ``MenuSnapshotHost`` with it) works the model out from the live state in a view of its own and
/// ``offer(_:)``s each reading; the snapshot passes one on only when the menu would show something
/// else (`same`, `==` by default; pass an equality that ignores order to keep a list's order still),
/// and never while the menu says it is open (``setPresented(_:)``): the last reading lands when it
/// closes. Fixes this replaced, one menu at a time: the composer's attach and + menus (#84821), New
/// Workspace's Open Recent (#86634).
@MainActor
@Observable
public final class MenuSnapshot<Model: Equatable> {
    /// The model the menu shows; nil until the first reading.
    public private(set) var model: Model?
    @ObservationIgnored private let same: (Model, Model) -> Bool
    @ObservationIgnored private let passesWhileOpen: (Model, Model) -> Bool
    @ObservationIgnored private var presented = false
    @ObservationIgnored private var pending: Model?

    /// `same`: the two models list the same menu (default `==`). `passesWhileOpen`: a change an
    /// open menu must take at once (the menu's subject went away), from the shown model to the
    /// reading; none by default.
    public init(same: @escaping (Model, Model) -> Bool = { $0 == $1 },
                passesWhileOpen: @escaping (Model, Model) -> Bool = { _, _ in false }) {
        self.same = same
        self.passesWhileOpen = passesWhileOpen
    }

    /// A new reading of the live state. Kept for the menu only when the menu is closed and the
    /// reading lists something else; while it is open it waits for ``setPresented(_:)`` false,
    /// unless `passesWhileOpen` lets it through.
    public func offer(_ reading: Model) {
        if presented, !(model.map { passesWhileOpen($0, reading) } ?? true) {
            pending = reading
            return
        }
        pending = nil
        if let model, same(model, reading) { return }
        model = reading
    }

    /// The menu opened (true) or closed (false). A reading that came while it was open lands at close.
    public func setPresented(_ open: Bool) {
        guard presented != open else { return }
        presented = open
        if !open, let reading = pending {
            pending = nil
            offer(reading)
        }
    }

    public var isPresented: Bool { presented }
}

/// What a menu's rows do, kept for its owner's life (`@State private var actions = MenuActions<X>()`) and
/// set again on each run of the owner (`actions.run = { ... }`). A menu view whose fields are plain
/// values and kept objects like this one is equal from one run of its owner to the next, so SwiftUI
/// skips it; a closure field is a new value on every run, and iOS 27 then built the menu again even
/// behind `.equatable()` (#84821). Use it for a menu inside a view that must re-run (a grid that
/// reads its tabs, a composer that reads its draft).
@MainActor
public final class MenuActions<Input> {
    public var run: @MainActor (Input) -> Void = { _ in }

    public init() {}

    public func callAsFunction(_ input: Input) { run(input) }
}

public extension MenuActions where Input == Void {
    func callAsFunction() { run(()) }
}

public extension Array where Element: Hashable {
    /// The same elements, in any order (a menu model's `same` that keeps its list's order still).
    func sameMembers(as other: [Element]) -> Bool {
        count == other.count && Set(self) == Set(other)
    }
}
