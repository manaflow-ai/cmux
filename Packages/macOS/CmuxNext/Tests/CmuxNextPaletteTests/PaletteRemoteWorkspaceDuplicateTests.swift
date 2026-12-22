import CmuxNextActions
import CmuxNextPalette
import Testing

@Suite struct PaletteRemoteWorkspaceDuplicateTests {
    @Test func legacyRemoteWorkspaceRowIsHiddenWhileTheCanonicalRowRemains() {
        let registry = ActionRegistry.standard()
        registry.bind("remote.newWorkspace") {}
        registry.bind("workspace.newOnMachine") {}
        let rows = RegistryPaletteProvider(registry: registry, includeUnbound: false).makeItems().compactMap(\.actionID)
        #expect(!rows.contains("remote.newWorkspace"))
        #expect(rows.contains("workspace.newOnMachine"))
    }
}
