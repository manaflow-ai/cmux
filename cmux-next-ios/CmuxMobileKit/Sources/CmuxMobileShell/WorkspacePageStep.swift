/// How the Workspaces stack shows a workspace that a link, a tapped notification or a Feed item
/// opens, decided from the workspaces whose pages are in the stack now (bottom first, by the id
/// the store resolves each to). Pure; ``ShellModel/showWorkspacePage(_:tabID:)`` applies it.
///
/// A second page of a workspace whose page is already in the stack is never built. Both pages
/// would show the same tabs through the same hosts: one terminal controller and one size claim
/// per tab. The new page takes the controller and claims; the old page's teardown, which runs
/// after its pop, ends the claim and leaves the new page on a dead frame, or on a blank page
/// when the push lands during the pop (size-yield-proof, 2026-12-05).
enum WorkspacePageStep: Equatable {
    /// No workspace page is up: push this workspace's page.
    case push
    /// This workspace's page is in the stack: keep the stack up to and including it (anything
    /// pushed above it goes) and show the tab on that page, in place.
    case inPlace(keep: Int)
    /// Another workspace's page is up: this workspace's page takes its place
    /// (``ShellModel/present(workspace:)``).
    case replace

    static func decide(stack: [String], opening workspaceID: String) -> WorkspacePageStep {
        if let index = stack.firstIndex(of: workspaceID) { return .inPlace(keep: index + 1) }
        return stack.isEmpty ? .push : .replace
    }
}
