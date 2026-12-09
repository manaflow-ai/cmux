public import CmuxNextActions
public import CmuxNextSettings
public import CmuxNextTerminal

/// `terminal.connectedDevices` (Aziz, 2026-12-04): a terminal tab's Connected Devices popover, the
/// Mac twin of the iPhone's Tab > Connected Devices sheet. The dimensions chip's click, the tab's
/// right-click row and the palette run this one action on the tab, and each opens the same popover
/// (``TerminalLinkSizing/toggleConnectedDevices(over:settings:takeOver:)``) over the same state: the
/// terminal's size state from its view's link, and this Mac's Terminal Size When Shared
/// (`mobile.terminalSizing`, `mobile.terminalSizingOrder`), the keys the iPhone's sheet writes
/// through the daemon (`set-host-size-policy`), so a change on either shows on both.
@MainActor
public struct ConnectedDevicesAction {
    public init() {}
    public static let action: ActionID = "terminal.connectedDevices"

    /// A tab's right-click leaves Connected Devices… out unless another view shows the tab's
    /// terminal, and on a menu that acts on several selected tabs (a browser tab has no terminal).
    /// The palette, the CLI and MCP keep the action (it refuses a tab with no terminal).
    static func hidesRow(_ invocation: ActionInvocation, sharing: TerminalSizeSharing?) -> Bool {
        invocation.actsOnTabSelection || sharing?.isSharedElsewhere != true
    }

    /// The dimensions chip runs the action on its tab, the one its tab's right-click row runs.
    public static func offer(on view: TerminalHostView, tab: String, registry: ActionRegistry) {
        let invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: tab), origin: .user)
        view.onOpenConnectedDevices = { [weak registry] in _ = registry?.perform(action, invocation: invocation) }
    }

    /// Binds the action: `terminal` names the invocation's terminal session (nil: not a terminal tab,
    /// refused). The popover shows in the invocation's turn; its writes are the person's clicks later.
    public static func bind(into registry: ActionRegistry, settings: SettingsController?, refuse: @escaping @MainActor (String) -> Void,
                            notATerminal: String, terminal: @escaping @MainActor (ActionInvocation) -> TerminalSession?) {
        registry.bindEffect(action, effect: { invocation in
            guard let session = terminal(invocation) else {
                refuse(notATerminal)
                return .done
            }
            session.sizing.toggleConnectedDevices(over: session.view, settings: settings.map(TerminalSizingSettingsFile.init),
                                                  takeOver: { [weak session] in session?.takeOverSize(setLatest: $0) })
            return .done
        })
        // Asked while a menu builds: a tab it cannot find reads as not shared, with no refusal.
        ActionTargetVisibility.hide(action, in: registry) { [weak registry] invocation in
            hidesRow(invocation, sharing: registry?.withoutRefusals { terminal(invocation) }?.sizing.sharing)
        }
    }
}

/// This Mac's Terminal Size When Shared as Connected Devices reads and writes it: the settings
/// snapshot, the modes' titles from the settings schema (the Settings window's own), and one
/// validated write as the person (a click in the popover) through the Settings window's write path.
@MainActor
struct TerminalSizingSettingsFile: TerminalSizingSettings {
    let settings: SettingsController

    var modes: [TerminalConnectedDevicesView.Mode] {
        guard case .choice(let choices)? = SettingsSchema.descriptor(for: MobileSettings.terminalSizingPath)?.kind else { return [] }
        return choices.map { TerminalConnectedDevicesView.Mode(value: $0.value, title: $0.title) }
    }

    var mode: String { settings.snapshot.mobile.terminalSizing.rawValue }
    var order: [String] { settings.snapshot.mobile.terminalSizingOrder }

    func write(mode: String?, order: [String]?) async throws {
        var writes: [(path: [String], value: JSONValue?)] = []
        if let order { writes.append((MobileSettings.terminalSizingOrderPath, .array(order.map(JSONValue.string)))) }
        if let mode { writes.append((MobileSettings.terminalSizingPath, .string(mode))) }
        try await settings.setSettings(writes, by: SettingWriter.currentRun())
    }
}
