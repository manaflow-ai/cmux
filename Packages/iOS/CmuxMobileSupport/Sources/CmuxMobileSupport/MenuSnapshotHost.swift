#if canImport(SwiftUI)
public import SwiftUI

/// Reads a menu's model from the live state in its own body (so that state re-runs only this
/// empty view) and offers each reading to `snapshot` (``MenuSnapshot``).
public struct MenuSnapshotReader<Model: Equatable>: View {
    let snapshot: MenuSnapshot<Model>
    let read: () -> Model

    public init(snapshot: MenuSnapshot<Model>, read: @escaping () -> Model) {
        self.snapshot = snapshot
        self.read = read
    }

    public var body: some View {
        let snapshot = snapshot
        Color.clear
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .onChange(of: read(), initial: true) { _, reading in snapshot.offer(reading) }
    }
}

/// A menu, or a view holding menus, drawn from a ``MenuSnapshot`` of `read`: the live state `read`
/// touches re-runs only the reader behind it, and `content` runs again only when the snapshot
/// passes on a new model. `content` gets the snapshot too, to say when its menu opens and closes
/// (``MenuSnapshot/setPresented(_:)``) where it can tell.
///
/// The rule for every menu in the app (cmux-next-ios/CLAUDE.md, "Menus that hold still"): one whose content is
/// worked out from live state takes it through this host, never straight from the store.
public struct MenuSnapshotHost<Model: Equatable, Content: View>: View {
    @State private var snapshot: MenuSnapshot<Model>
    let read: () -> Model
    let content: (Model, MenuSnapshot<Model>) -> Content

    public init(same: @escaping (Model, Model) -> Bool = { $0 == $1 },
                passesWhileOpen: @escaping (Model, Model) -> Bool = { _, _ in false },
                read: @escaping () -> Model,
                @ViewBuilder content: @escaping (Model, MenuSnapshot<Model>) -> Content) {
        _snapshot = State(initialValue: MenuSnapshot(same: same, passesWhileOpen: passesWhileOpen))
        self.read = read
        self.content = content
    }

    public var body: some View {
        let snapshot = snapshot
        // Until the reader's first reading lands, the model read here (this run only: after it,
        // this body reads the snapshot alone).
        content(snapshot.model ?? read(), snapshot)
            .background { MenuSnapshotReader(snapshot: snapshot, read: read) }
    }
}
#endif
