public import CmuxNextActions
public import CmuxNextDevices
public import CmuxNextPalette

/// One root palette row per device Screen Sharing lists ("Screen Sharing: Studio"), so typing a
/// machine's name opens its screen in one step instead of opening Screen Sharing and then choosing it.
/// A row runs `macScreen.open` with that device, the action the Screen Sharing page and the CLI
/// (`cmux tab new-mac-screen --device NAME [--scope view|full]`) run; the hub still asks the host and owns the session.
extension MacScreenPages {
    static let paletteProviderID = "macScreen.devices"
    static let paletteAction: ActionID = "macScreen.open"

    /// The devices Screen Sharing lists to view, as its home page lists them; empty while signed out.
    public var viewableDevices: [HubDevice] {
        hub.map { MacScreenHomeSnapshot.listed($0.otherDevices) } ?? []
    }

    /// The root provider: the signed-in hub's devices, read on each open; none for the empty query.
    public func paletteProvider(registry: ActionRegistry) -> AsyncPaletteProvider {
        let action = Self.paletteAction
        return AsyncPaletteProvider(id: Self.paletteProviderID, showsItemsForEmptyQuery: false) { [weak self, weak registry] in
            guard let self, let registry, registry.isAvailable(action) else { return [] }
            return Self.paletteRows(devices: viewableDevices, actionTitle: registry.title(for: action),
                                    hubConnected: hub?.connection == .connected, access: { [weak self] device in
                guard let hub = self?.hub else { return MacScreenAccess(.ask) }
                return MacScreenAccess(hub.scope(host: device.id, viewer: hub.identity.id))
            }, canOpenGrant: { [weak self] in self?.canOpenGrant(for: $0) == true }, openGrant: { [weak self] device in
                self?.openGrant(for: device.id, expectedDaemonID: device.screenShare?.daemonId)
            }) { [weak registry] in
                _ = registry?.perform(action, invocation: $0)
            }
        }
    }

    /// The rows for `devices`, titled by the action ("Screen Sharing: Studio"); `perform` runs the open.
    static func paletteRows(devices: [HubDevice], actionTitle: String?, hubConnected: Bool = true,
                            access: (HubDevice) -> MacScreenAccess = { _ in MacScreenAccess(.ask) },
                            canOpenGrant: (HubDevice) -> Bool = { _ in false },
                            openGrant: @escaping @MainActor (HubDevice) -> Void = { _ in },
                            perform: @escaping @MainActor (ActionInvocation) -> Void) -> [PaletteItem] {
        guard let actionTitle, !actionTitle.isEmpty else { return [] }
        let connect = L.t("macScreen.toolbar.connect", "Connect")
        // A Windows PC is listed on the page ("Can’t view yet") but has no screen to open from here yet.
        return MacScreenHomeSnapshot.listed(devices).filter { !$0.name.isEmpty && $0.platform != .windows }.map { device in
            let scope = access(device)
            let state = device.screenShare.map { _ in
                MacScreenHomeView.rowState(.init(device, access: scope, hubConnected: hubConnected))
            }
            let reason: String? = switch state {
            case .needsGrant: MacScreenHomeView.grantTitle(device.screenShare)
            case .offline: MacScreenHomeView.offlineTitle(lastSeenAt: device.lastSeenAt)
            case .blocked: MacScreenPickerMenu.reason(.notAllowed)
            case .sharingOff: MacScreenPickerMenu.reason(.sharingOff)
            case .notInstalled, .notViewable: MacScreenPickerMenu.reason(.notInstalled)
            case .readyToShare, .usable, nil: nil
            }
            let opensGrant = state == .needsGrant && canOpenGrant(device)
            return PaletteItem(
                id: "\(paletteProviderID):\(device.id)",
                title: "\(actionTitle): \(device.name)",
                subtitle: reason,
                symbol: MacScreenHomeView.glyph(device.platform ?? .macos),
                keywords: [device.name, "screen sharing", "screen share", "share screen", "remote desktop", "vnc", "view", "device", "machine"],
                isEnabled: reason == nil || opensGrant,
                primary: PaletteCommand(id: opensGrant ? "grant" : "open",
                                        title: opensGrant ? MacScreenHomeView.allowScreenSharingTitle : connect,
                                        symbol: "return", effect: .perform {
                    if opensGrant { openGrant(device) }
                    else if reason == nil { perform(ActionInvocation(arguments: ["device": .string(device.id)], origin: .user)) }
                }),
                frecencyKey: "\(paletteProviderID):\(device.id)"
            )
        }
    }
}
