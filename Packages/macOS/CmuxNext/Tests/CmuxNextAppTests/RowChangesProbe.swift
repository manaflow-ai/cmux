import CmuxNextCompat
import Foundation

/// A `WorkspaceRowChanges` of a test's own, with what it published: the stores under test are handed `rows`, and each
/// key they report resolves to a made-up workspace id that says which key it was (`session:<id>`, `tab:<id>`,
/// `surface:<id>`), so a test reads exactly which keys a write named.
@MainActor final class RowChangesProbe {
    let rows = WorkspaceRowChanges()
    /// Each report since the last ``took(_:)``: the workspaces it named, sorted.
    private(set) var reports: [[String]] = []
    /// Each all-rows report's cause since the last ``took(_:)``.
    private(set) var alls: [String] = []

    init() {
        rows.resolvers.session = { ["session:\($0)"] }
        rows.resolvers.tab = { ["tab:\($0)"] }
        rows.resolvers.surface = { ["surface:\($0)"] }
        rows.add(self) { [unowned self] change in
            switch change {
            case let .workspaces(ids): self.reports.append(ids.sorted())
            case let .all(cause): self.alls.append("\(cause)")
            }
        }
    }

    /// The workspaces `body` named, sorted, each once; ``reports`` and ``alls`` are `body`'s alone after it.
    @discardableResult
    func took(_ body: () -> Void) -> [String] {
        (reports, alls) = ([], [])
        body()
        return Set(reports.joined()).sorted()
    }
}
