import CmuxNextActions
import CmuxNextPalette
import Testing

@Suite struct PaletteRemoteWorkspaceDuplicateTests {
    @Test func legacyRemoteWorkspaceRowIsHiddenWhileTheCanonicalRowRemains() throws {
        let registry = ActionRegistry.standard()
        let rows = Set(RegistryPaletteProvider(registry: registry, includeUnbound: true).makeItems().compactMap(\.actionID))
        #expect(!rows.contains("remote.newWorkspace"))
        #expect(rows.contains("workspace.newOnMachine"))
        let legacy = try #require(ActionCatalog.all.first { $0.id == "remote.newWorkspace" })
        #expect(legacy.isPaletteVisible)
        #expect(legacy.canonicalActionID == "workspace.newOnMachine")
    }
}
