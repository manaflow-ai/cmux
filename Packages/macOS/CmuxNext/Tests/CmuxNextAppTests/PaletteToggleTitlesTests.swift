import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextPalette
import Foundation
import Testing

/// Lawrence 2026-12-03, of Cmd-Shift-P listing "Add Workspace to Top/Remove from Top": "how can we make this more
/// intuitive?" A toggle's palette row named both of its changes ("Pin/Unpin Workspace", "Archive/Unarchive
/// Workspace") while its right-click row named the one it makes. The palette row now reads the change it makes on the
/// focused workspace, as the menu row does on the clicked one; Keyboard Shortcuts, the CLI and MCP keep the catalog's
/// title, since they have no workspace to read. The row runs through the real registry against a same-tree cmux-tui.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct PaletteToggleTitlesTests {
    /// The title the palette lists for `id` now, as an open of Cmd-Shift-P builds it.
    private static func row(_ services: AppServices, _ id: ActionID, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
        let items = RegistryPaletteProvider(registry: services.registry).makeItems()
        return try #require(items.first { $0.actionID == id }, "no palette row for \(id)", sourceLocation: sourceLocation).title
    }

    @Test func pinWorkspaceReadsAsTheChangeItMakesOnTheFocusedWorkspace() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            let workspace = try #require(services.windows.active?.workspaceContent?.workspace, "the window shows no workspace")
            let pins = PinCommands(context: AppActionContext(services: services))
            #expect(!pins.isWorkspacePinned(workspace), "a fresh workspace is pinned")
            #expect(try Self.row(services, "palette.toggleWorkspacePin") == "Pin Workspace")
            #expect(try Self.row(services, "workspace.toggleArchive") == "Archive Workspace")

            #expect(services.registry.perform("palette.toggleWorkspacePin", invocation: ActionInvocation()), "the palette's Pin Workspace did not run")
            try await PinnedPageTests.until({ pins.isWorkspacePinned(workspace) }, report: { "Pin Workspace left \(workspace.id) unpinned" })
            #expect(try Self.row(services, "palette.toggleWorkspacePin") == "Unpin Workspace")

            // Keyboard Shortcuts, the CLI and MCP have no workspace to read: they keep the catalog's title.
            #expect(services.registry.descriptor(for: "palette.toggleWorkspacePin")?.title == "Pin/Unpin Workspace")
        }
    }
}
