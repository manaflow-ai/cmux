import os

extension ActionRegistry {
    /// One owner per action, and every bound id in the catalog: tests check both (`noActionIsBoundTwice`,
    /// `everyBoundActionIsInTheCatalog`); at runtime a Debug dogfood build must not crash, so only a fault.
    public func logBindingProblems() {
        for (problem, ids) in [("bound twice", duplicateBindings), ("not in the catalog, left unbound", uncataloguedBindings)] where !ids.isEmpty {
            Logger(subsystem: "com.cmuxterm.app.next", category: "actions").fault("actions \(problem, privacy: .public): \(ids.map(\.rawValue).joined(separator: ", "), privacy: .public)")
        }
    }
}
