import CmuxNextActions
import Testing

/// `RegistryKeyBindings.run` marks its invocation with `byShortcut = true`, whereas a direct
/// `ActionRegistry.perform` (palette, menu, sidebar control) leaves `byShortcut = false`.
@MainActor @Suite struct ShortcutRunMarkTests {
    @Test func keyBindingRunIsMarkedAndDirectRunIsNot() {
        let registry = ActionRegistry.standard()
        var runs: [ActionInvocation] = []
        registry.bind("newSurface", invoke: { runs.append($0) })

        RegistryKeyBindings(registry).run(KeyBinding(keys: [], command: "newSurface"), keyContext: registry.context)
        #expect(registry.perform("newSurface", invocation: ActionInvocation()))

        #expect(runs.map(\.byShortcut) == [true, false])
    }
}
