import SwiftUI

/// The app's root (the engine home) keeps the cmux mobile link app mounted behind the engine
/// while the person uses the engine. These two values tell the mounted app whether it is in
/// front, and give it a way to come to front.
///
/// While it is not in front, the mounted app holds its own root sheets, alerts and full-screen
/// covers (a Mac's invite, a call's screen, ...) instead of showing them over the engine; they
/// show when it comes to front. A screen that needs the person now (a call) brings it to front.
public extension EnvironmentValues {
    /// False while the cmux mobile link app is mounted but hidden behind another root.
    var cmuxMobileRootIsFront: Bool {
        get { self[CmuxMobileRootIsFrontKey.self] }
        set { self[CmuxMobileRootIsFrontKey.self] = newValue }
    }

    /// Brings the cmux mobile link app to front; nil when it is the app's only root.
    var cmuxMobileBringRootToFront: CmuxMobileBringRootToFront? {
        get { self[CmuxMobileBringRootToFrontKey.self] }
        set { self[CmuxMobileBringRootToFrontKey.self] = newValue }
    }
}

public struct CmuxMobileBringRootToFront: Sendable {
    private let action: @MainActor @Sendable () -> Void

    public init(_ action: @escaping @MainActor @Sendable () -> Void) {
        self.action = action
    }

    @MainActor public func callAsFunction() {
        action()
    }
}

public extension Binding {
    /// The binding's item while `front`, else nil: a sheet or cover driven by it is held while
    /// its root is hidden and shows when the root comes to front. Writes go through unchanged.
    func shown<Wrapped>(when front: Bool) -> Binding<Wrapped?> where Value == Wrapped? {
        Binding<Wrapped?>(get: { front ? wrappedValue : nil }, set: { wrappedValue = $0 })
    }
}

private struct CmuxMobileRootIsFrontKey: EnvironmentKey {
    static let defaultValue = true
}

private struct CmuxMobileBringRootToFrontKey: EnvironmentKey {
    static let defaultValue: CmuxMobileBringRootToFront? = nil
}
