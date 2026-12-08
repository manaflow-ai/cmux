/// The binding table view of a registry (plans/cmux-next/keybindings.md
/// section 4): the table every key-down resolves against, whether an action
/// can run in a window's context, and running a resolved binding there.
@MainActor
public struct RegistryKeyBindings {
    public let registry: ActionRegistry

    public init(_ registry: ActionRegistry) {
        self.registry = registry
    }

    /// The binding table, rebuilt when a binding changes (same lifetime as
    /// the registry's shortcut index).
    ///
    /// Layers (GHOSTTY-CONFIG keybind order): Ghostty fallbacks (every
    /// routed Ghostty keybind), defaults (the tab-switch entries of
    /// ``KeyBindingDefaults``, then the catalog's default keys, then the
    /// scoped defaults that replace a global key in their context), app
    /// entries, the keybinds the user's Ghostty config changed (app-wide;
    /// keys it claims lose their default entries), then user entries (cmux.json, then keybindings.json;
    /// ``KeyBindingLayers``). A later entry wins. Inside a layer, entries are ordered by the number
    /// of context facts their action requires, so a more specific default
    /// (Cmd-R Reload in a page) comes after a general one (Cmd-R Rename
    /// Tab), and catalog order breaks a tie (the first catalog action wins).
    public var table: KeyBindingTable {
        let workspaceTabKeys = registry.includesWorkspaceTabKeys()
        let index = registry.currentShortcutIndex()
        if let table = index.bindingTable, index.bindingTableHasWorkspaceTabKeys == workspaceTabKeys { return table }
        let table = makeTable()
        registry.shortcutIndex?.bindingTable = table
        registry.shortcutIndex?.bindingTableHasWorkspaceTabKeys = workspaceTabKeys
        registry.shortcutIndex?.subtables = [:]
        return table
    }

    /// The entries of ``table`` that `keep` keeps, as a table, built once per binding change and
    /// cached under `name` (the palette resolves every key-down against its own entries).
    /// `keep` must give the same answer for a name every time.
    public func subtable(_ name: String, keeping keep: (KeyBinding) -> Bool) -> KeyBindingTable {
        let full = table
        if let cached = registry.shortcutIndex?.subtables[name] { return cached }
        let sub = KeyBindingTable(full.entries.filter(keep))
        registry.shortcutIndex?.subtables[name] = sub
        return sub
    }

    /// Bound, available in `context` (the key window's facts), and enabled, or disabled by a reason
    /// a person's key may take a recovery past (``ActionRecovery``: Sign In, then the action).
    public func canPerform(_ id: ActionID, in context: ActionContext) -> Bool {
        guard let action = registry.action(for: id), registry.isAvailable(id, in: context) else { return false }
        if action.checksFocusedTargetForShortcut,
           action.targetUnavailableReason?(ActionInvocation(keyContext: context)) != nil { return false }
        if action.isEnabled() { return true }
        var invocation = ActionInvocation()
        invocation.keyContext = context
        return registry.personRecovery(for: id, invocation) != nil
    }

    /// Runs a resolved binding with the context of the window whose key
    /// ran it, so availability is checked against that window, never
    /// against the context another window published. `target`: the object the key was typed for when it is not the
    /// focused one (a key held for a terminal still being made, run after the focus moved on).
    @discardableResult
    public func run(_ binding: KeyBinding, keyContext: ActionContext, target: ActionTargetRef? = nil) -> Bool {
        var invocation = ActionInvocation(arguments: binding.arguments)
        invocation.target = target
        if let argument = binding.argument {
            let schema = registry.descriptor(for: binding.command)?.arguments.first
            invocation.arguments[schema?.name ?? "value"] = schema?.parse(argument) ?? .string(argument)
        }
        invocation.keyContext = keyContext
        return registry.perform(binding.command, invocation: invocation)
    }

    /// The `when` a shipped default entry of `id` on `keys` carries (the action's context and the
    /// keys it yields: the code editor's, a terminal program's, a web page's, a text field's), as
    /// the table builds it. A cmux.json override equal to the default is that entry again.
    public func shippedWhen(for id: ActionID, keys: [Shortcut]) -> WhenClause? {
        let requires = registry.descriptor(for: id)?.requires ?? []
        return Self.keyWhen(scopes(id).defaultWhen, keys: keys, yieldsToTextInput: requires.isEmpty)
    }

    /// `when`: the context of every entry of `id` (its `requires`, Home's chat scope);
    /// `defaultWhen`: a shipped default's, with the keys it yields to others.
    private func scopes(_ id: ActionID) -> (when: WhenClause?, defaultWhen: WhenClause?) {
        var when = WhenClause.requiring(registry.descriptor(for: id)?.requires ?? [])
        // Home's conversation keys run on Home only, whoever bound them (a Settings rebind too).
        if KeyBindingDefaults.homeChatScoped.contains(id) {
            when = WhenClause.and([when, KeyBindingDefaults.onHomeChats].compactMap { $0 })
        } else if KeyBindingDefaults.homeScoped.contains(id) {
            when = WhenClause.and([when, KeyBindingDefaults.onChiefZoom].compactMap { $0 })
        }
        // The code editor's editing chords win over these defaults (R127).
        var defaultWhen = KeyBindingDefaults.yieldsToCodeEditor.contains(id)
            ? WhenClause.and([when, .not(.has(KeyContext.codeEditorFocusedKey))].compactMap { $0 }) : when
        // A terminal program's own keys win over these defaults (amendment 3).
        if KeyBindingDefaults.yieldsToTerminal.contains(id) {
            defaultWhen = WhenClause.and([defaultWhen, KeyBindingDefaults.notTerminal].compactMap { $0 })
        }
        // An agent chat's or web page's own keys win over these defaults (Cmd-Return steers).
        if KeyBindingDefaults.yieldsToWebContent.contains(id) {
            defaultWhen = WhenClause.and([defaultWhen, KeyBindingDefaults.notWebContent].compactMap { $0 })
        }
        return (when, defaultWhen)
    }

    /// A focused text field's own keys win over these defaults (Cmd-Return steers the chat); an
    /// action scoped to a surface (`requires`: the omnibar, the file explorer) keeps them.
    private static func keyWhen(_ defaultWhen: WhenClause?, keys: [Shortcut], yieldsToTextInput: Bool) -> WhenClause? {
        guard yieldsToTextInput, keys.count == 1, KeyBindingDefaults.textInputKeys.contains(keys[0]) else { return defaultWhen }
        return WhenClause.and([defaultWhen, KeyBindingDefaults.notTextInput].compactMap { $0 })
    }

    private func makeTable() -> KeyBindingTable {
        typealias Ranked = (binding: KeyBinding, specificity: Int, order: Int)
        var layers: [KeyBinding.Source: [Ranked]] = [:]
        var ids = registry.descriptors.map(\.id)
        ids += registry.actions.map(\.id).filter { registry.descriptorIndexByID[$0] == nil }
        for (order, id) in ids.enumerated() where registry.disabledFeature(for: id) == nil {
            let requires = registry.descriptor(for: id)?.requires ?? []
            let (when, defaultWhen) = scopes(id)
            let specificity = requires.rawValue.nonzeroBitCount
            let yieldsToTextInput = requires.isEmpty
            func add(_ keys: [Shortcut], argument: String?, source: KeyBinding.Source) {
                let keyWhen = Self.keyWhen(defaultWhen, keys: keys, yieldsToTextInput: yieldsToTextInput)
                let binding = KeyBinding(keys: keys, command: id, argument: argument, when: source == .default ? keyWhen : when, source: source)
                layers[source, default: []].append((binding, specificity, order))
            }
            // `{"any": [...]}`: the keys after the override are cmux.json entries too.
            for keys in registry.alternateShortcuts[id] ?? [] {
                guard let last = keys.last else { continue }
                for (key, argument) in expandFamily(id, last) { add(Array(keys.dropLast()) + [key], argument: argument, source: .user) }
            }
            let userChord = registry.chordOverrides[id] != nil
            if let chord = registry.effectiveChord(for: id) {
                for (second, argument) in expandFamily(id, chord.second) {
                    add([chord.first, second], argument: argument, source: userChord ? .user : .default)
                }
                if userChord { continue }
            }
            guard let shortcut = registry.effectiveShortcut(for: id) else { continue }
            for (key, argument) in expandFamily(id, shortcut) { add([key], argument: argument, source: source(id, shortcut)) }
        }
        let extra = registry.keyBindingLayers
        let enabled = { (entry: KeyBinding) in registry.disabledFeature(for: entry.command) == nil }
        let fallbacks = extra.ghostty.filter { $0.source == .ghosttyFallback && enabled($0) }
        var entries = KeyBindingDefaults.entries(registry: registry)
        let removals = extra.removals
        // A removal takes out default and app entries, never a Ghostty keybind.
        let isRemoved = { (entry: KeyBinding) in !entry.source.isGhostty && removals.contains { $0.removes(entry) } }
        var removed: [KeyBinding] = []
        // A key the user's Ghostty config claims (terminal action, unbind or
        // a keybind of its own) has no cmux default entry; cmux.json's stay.
        let claims = Set(extra.ghosttyClaims)
        let isClaimed = { (entry: KeyBinding) in entry.source == .default && entry.keys.count == 1 && claims.contains(entry.keys[0]) }
        var claimed: [KeyBinding] = []
        for source in KeyBinding.Source.allCases {
            if source == .user, !removals.isEmpty {
                removed = entries.filter(isRemoved)
                entries.removeAll(where: isRemoved)
            }
            let ranked = (layers[source] ?? []).sorted { lhs, rhs in
                lhs.specificity != rhs.specificity ? lhs.specificity < rhs.specificity : lhs.order > rhs.order
            }
            entries += ranked.map(\.binding)
            switch source {
            case .ghosttyFallback: break
            case .default:
                entries += KeyBindingDefaults.scopedEntries(registry: registry)
                // After the catalog defaults and the tab-cycle aliases, so they win where they hold;
                // still cmux defaults: the user's Ghostty config and cmux.json win over them.
                entries += KeyBindingDefaults.workspacesAsTabs(registry: registry)
                // On Home the tab keys move through the chat list.
                entries += KeyBindingDefaults.homeChatSwitching(registry: registry)
            case .app: entries += extra.app.filter(enabled)
            case .ghostty:
                claimed = entries.filter(isClaimed)
                entries.removeAll(where: isClaimed)
                entries += extra.ghostty.filter { $0.source == .ghostty && enabled($0) }
            case .user: entries += extra.user.filter(enabled)
            }
        }
        return KeyBindingTable(fallbacks + entries, removed: removed, claimedByGhostty: claimed)
    }

    /// A user override equal to the catalog default stays a default entry,
    /// so writing the default key into cmux.json changes nothing.
    /// An action with alternates (`{"any": [...]}`) has all its keys as
    /// cmux.json entries, so one of them never yields where another runs.
    private func source(_ id: ActionID, _ shortcut: Shortcut) -> KeyBinding.Source {
        if registry.alternateShortcuts[id] != nil { return .user }
        guard let override = registry.shortcutOverrides[id], override != nil else { return .default }
        return override == registry.descriptor(for: id)?.defaultShortcut ? .default : .user
    }

    /// A numbered family's keys `1` to `9` with their digit, else the key.
    private func expandFamily(_ id: ActionID, _ shortcut: Shortcut) -> [(Shortcut, String?)] {
        guard registry.isDigitFamily(id, shortcut) else { return [(shortcut, nil)] }
        return (1...9).map { (Shortcut(String($0), modifiers: shortcut.modifiers), String($0)) }
    }
}
