import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextDevices
import CmuxNextWakeups
import Foundation

/// What the home page reads of the device hub: the hub (while signed in),
/// this Mac as a host, and whether the build has a hub at all.
@MainActor
public struct MacScreenHomeDevices {
    let box: MacScreenHubBox
    let hubHost: MacScreenHubHost
    let store: MacScreenStore
    /// Set up cmux and Start cmux on a Mac of the list.
    let setup: MacScreenDeviceSetup

    init(pages: MacScreenPages) {
        box = pages.hubBox
        hubHost = pages.hubHost
        store = pages.store
        setup = pages.deviceSetup
    }
}

/// The home page's Your Devices section: the user's other devices that
/// share Mac Screen, online state and this Mac's access to each, Connect
/// with View Only or Full Control, Change Access. Allow Mac Screen on This
/// Mac is in `MacScreenHomeView+Sharing.swift`.
extension MacScreenHomeView {
    private var setupControls: MacScreenSetupControls { MacScreenSetupControls(setup: devices?.setup) }

    // MARK: Your Devices

    func yourDevices(_ devices: MacScreenHomeSnapshot.Devices, look: MacScreenDevicesLook = .quiet,
                     placement: MacScreenSetupPlacement = .standard) -> NSView {
        let content: NSView
        var meta: String?
        switch devices {
        case let .note(text):
            if text == L.t("macScreen.home.noSharedDevices", "Turn on Allow Mac Screen on another Mac to connect to it here.") {
                content = MacScreenHomeParts.emptyCard(
                    title: L.t("macScreen.home.noSharedDevicesTitle", "None of your other devices share Mac Screen"),
                    detail: text
                )
            } else if text == L.t("macScreen.home.devicesLoading", "Loading your devices…") {
                content = MacScreenHomeParts.note(text)
            } else {
                content = MacScreenHomeParts.errorCard(detail: text)
            }
        case let .signedOut(text):
            content = MacScreenHomeParts.signedOutCard(
                title: L.t("macScreen.home.signInTitle", "Sign in to cmux"),
                detail: text,
                backend: actions.signInBackend
            ) { [weak self] in self?.actions.signIn() }
        case let .list(list):
            let offline = list.filter { Self.rowState($0) == .offline }.count
            meta = MacScreenHomeParts.devicesMeta(online: list.count - offline, offline: offline)
            // A long list builds only the rows in view (`MacScreenLazyRows`); the classic look (a debug look) builds all.
            let items = look == .classic ? list.map { d in MacScreenLazyRows.Item(kind: d.id) { self.classicRow(d, placement: placement) } } : quietRows(list, look: look)
            content = MacScreenLazyRows.content(items, eager: look == .classic, separator: colors.borders ? { [weak self] in self?.rowSeparator() ?? NSView() } : nil,
                                                paint: { [weak self] in self?.paint($0) }, resized: { [weak self] in self?.needsLayout = true })
        }
        return MacScreenHomeParts.section(L.t("macScreen.home.yourDevices", "Your Devices"), meta: meta, content: content)
    }

    // MARK: Quiet rows (Leo 2026-11-16: "this needs to shut up")

    /// What a row can do now, which is all it says.
    enum RowState: Equatable {
        /// Online, sharing, and it lets this Mac ask: name, dot, View Only and Full Control.
        case usable
        /// Online, sharing off: one word, no buttons.
        case sharingOff
        /// Online, and it does not let this Mac in: one word, no buttons.
        case blocked
        /// Online, and a screen this Mac cannot open yet (a Windows PC): one word, no buttons.
        case notViewable
        /// Offline: the name alone, dim.
        case offline
    }

    static func rowState(_ device: MacScreenHomeSnapshot.Device) -> RowState {
        // Offline counts only while this Mac's hub link is up; until then the hub's word may be stale and the
        // row stays openable (the pane's Connect card says what it finds).
        guard device.online || !device.onlineKnown else { return .offline }
        if !device.viewable { return .notViewable }
        if !device.access.allowsRequests { return .blocked }
        return device.macScreenShared ? .usable : .sharingOff
    }

    /// Viewable Macs first, then online ones that are not, then offline ones (folded, listed or counted by `look`).
    private func quietRows(_ list: [MacScreenHomeSnapshot.Device], look: MacScreenDevicesLook) -> [MacScreenLazyRows.Item] {
        let order: [RowState] = [.usable, .sharingOff, .blocked, .notViewable]
        let row = { [weak self] (d: MacScreenHomeSnapshot.Device, state: RowState) in
            MacScreenLazyRows.Item(kind: "\(state)\(d.setup.showsStart)" + (d.setup.run == nil ? "" : d.id)) { self?.quietRow(d, state: state) ?? NSView() }
        }
        var views = order.flatMap { state in list.filter { Self.rowState($0) == state }.map { row($0, state) } }
        let offline = list.filter { Self.rowState($0) == .offline }
        guard !offline.isEmpty else { return views }
        switch look {
        case .quiet:
            views.append(MacScreenLazyRows.Item(view: offlineGroupRow(count: offline.count)))
            if offlineExpanded { views += offline.map { row($0, .offline) } }
        case .offlineLines, .classic:
            views += offline.map { row($0, .offline) }
        case .onlineOnly:
            let count = MacScreenText(String(format: L.t("macScreen.home.offlineCount", "%d offline"), offline.count),
                                      font: MacScreenType.detail, ink: \.tertiary)
            count.setAccessibilityIdentifier("macScreen.home.offlineCount")
            views.append(MacScreenLazyRows.Item(view: MacScreenStack.make(.horizontal, spacing: 0, alignment: .centerY, [count, MacScreenSpacer()],
                                                                          insets: NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))))
        }
        return views
    }

    private func quietRow(_ device: MacScreenHomeSnapshot.Device, state: RowState) -> NSView {
        let id = device.id
        let setup = device.setup.blocking(allowsRequests: device.access.allowsRequests)
        let subtitle: String?
        let subtitleInk: KeyPath<MacScreenColors, NSColor>
        let subtitleId: String?
        let trailing: NSView?
        switch state {
        case .usable:
            (subtitle, subtitleInk, subtitleId) = (L.t("macScreen.home.ready", "Ready"), \.success, nil)
            let more = MacScreenMenuButton(symbol: "ellipsis", accessibilityTitle: nil, id: "macScreen.home.more.\(device.name)")
            let setupDevice = setup.showsSetup ? device : nil
            more.makeMenu = { [weak self] in self?.moreMenu(id, setup: setupDevice) ?? NSMenu() }
            trailing = MacScreenStack.make(.horizontal, spacing: 7, alignment: .centerY, [
                MacScreenButton(L.t("macScreen.hub.view", "View Only"), id: "macScreen.home.view.\(device.name)") { [weak self] in
                    self?.actions.openDevice(id, .view)
                },
                MacScreenButton(L.t("macScreen.hub.control", "Full Control"), role: .primary, id: "macScreen.home.control.\(device.name)") { [weak self] in
                    self?.actions.openDevice(id, .full)
                },
                more,
            ])
        case .sharingOff, .blocked:
            subtitle = state == .blocked ? L.t("macScreen.home.blockedShort", "Not allowed") : L.t("macScreen.home.sharingOff", "Sharing off")
            subtitleInk = \.secondary
            subtitleId = "macScreen.home.\(state == .blocked ? "blocked" : "notShared").\(device.name)"
            let fix: ScreenPicker.Fix = state == .blocked ? .deviceAccess : .shareThisMac
            let host = device.name
            trailing = MacScreenButton(L.t("macScreen.guide.setUp", "Set Up…"), id: "macScreen.home.setUp.\(device.name)") { [weak self] in
                guard let self, let hub = devices?.box.hub else { return }
                let thisMac = MacScreenHostSetupGuide.ThisMac(id: hub.identity.id, name: hub.thisDevice?.name ?? hub.deviceName)
                MacScreenHostSetupGuide(host: host, fix: fix, thisMac: thisMac).present(in: window)
            }
        case .notViewable:
            (subtitle, subtitleInk, subtitleId, trailing) = (nil, \.tertiary, nil, notViewableWord(device))
        case .offline:
            // Start cmux on NAME is an offline row's one button: the only thing that row can do now.
            (subtitle, subtitleInk, subtitleId) = (L.t("macScreen.home.offline", "Offline"), \.tertiary, nil)
            trailing = setup.showsStart ? setupControls.startButton(device, compact: true) : nil
        }
        return MacScreenHomeParts.deviceRow(
            glyph: device.glyph, name: device.name, subtitle: subtitle, subtitleInk: subtitleInk, subtitleId: subtitleId,
            offline: state == .offline, trailing: trailing,
            checklist: setup.run.map { setupControls.checklist($0, device: device) },
            onDoubleClick: state == .usable ? { [weak self] in self?.actions.openDevice(id, nil) } : nil
        )
    }

    /// The quiet look's disclosure row for offline Macs: clean chevron and "Offline (N)" only.
    private func offlineGroupRow(count: Int) -> NSView {
        MacScreenHomeParts.offlineDisclosureRow(count: count, expanded: offlineExpanded) { [weak self] in
            guard let self else { return }
            offlineExpanded.toggle()
            if let built { build(built) }
        }
    }

    // MARK: Classic rows (Debug Settings `macScreen.devicesLook` = classic)

    private func classicRow(_ device: MacScreenHomeSnapshot.Device, placement: MacScreenSetupPlacement) -> NSView {
        let glyph = MacScreenGlyph(device.glyph, font: MacScreenType.glyph, width: 26)
        let status = MacScreenStack.make(.horizontal, spacing: 6, alignment: .centerY, [
            MacScreenFill.dot(device.online ? \.success : \.tertiary, side: 7),
            MacScreenText(device.online ? L.t("macScreen.home.online", "Online") : L.t("macScreen.home.offline", "Offline"),
                          font: MacScreenType.caption, ink: \.secondary),
            MacScreenText("·", font: MacScreenType.caption, ink: \.secondary),
            MacScreenText(String(format: L.t("macScreen.home.access", "Your access: %@"), device.access.title),
                          font: MacScreenType.caption, ink: \.secondary),
        ])
        let name = MacScreenText(device.name, font: MacScreenType.emphasized)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var labelViews: [NSView] = [name, status]
        if device.access.scope == .ask {
            labelViews.append(MacScreenText(L.t("macScreen.home.askDetail", "The first connect asks on that Mac."),
                                            font: MacScreenType.caption, ink: \.secondary, wraps: true))
        }
        let labels = MacScreenStack.make(.vertical, spacing: 2, alignment: .leading, labelViews)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let setup = device.setup.blocking(allowsRequests: device.access.allowsRequests)
        // Start cmux is the one button that can work while the Mac is offline: it is the row's default
        // button then, and Full Control steps down to a plain one (one primary per row).
        let startShows = setup.showsStart && placement != .below
        if placement == .below, setup.showsStart || setup.showsSetup {
            var line: [NSView] = []
            if setup.showsStart { line.append(setupControls.startButton(device, compact: true)) }
            if setup.showsSetup { line.append(setupControls.setupButton(device, compact: true)) }
            labels.setCustomSpacing(8, after: labelViews[labelViews.count - 1])
            labels.addArrangedSubview(MacScreenStack.make(.horizontal, spacing: 8, alignment: .centerY, line))
        }
        // Set Up cmux in the More menu (the standard placement); a row that can't connect has a More menu
        // with only that item.
        let menuSetup = placement == .standard && setup.showsSetup
        var views: [NSView] = [glyph, labels, MacScreenSpacer()]
        if placement == .buttons, setup.showsSetup { views.append(setupControls.setupButton(device, compact: false)) }
        // Offline counts only while this Mac's hub link is up; until then the hub's word may be stale and the
        // row stays openable (the pane's Connect card says what it finds).
        let reachable = device.online || !device.onlineKnown
        // Why the row can't connect, and its id: offline first, then a host that blocks this Mac (the hub refuses
        // a request without a prompt, so turning sharing on would not help), then sharing off.
        let unavailable: (text: String, id: String)? = if !reachable {
            (String(format: L.t("macScreen.home.offlineDetail", "Open cmux on %@ to share its screen."), device.name), "offline")
        } else if !device.access.allowsRequests {
            (String(format: L.t("macScreen.home.blocked", "%1$@ doesn’t allow this Mac. Change it on %2$@ in Settings › Devices."),
                    device.name, device.name), "blocked")
        } else if !device.macScreenShared {
            (String(format: L.t("macScreen.home.notSharedDetail", "Turn on Allow Mac Screen on %@ to share its screen."), device.name),
             "notShared")
        } else {
            nil
        }
        if startShows, !device.access.allowsRequests { views.append(setupControls.startButton(device, compact: false)) }
        if let unavailable {
            let reason = MacScreenText(unavailable.text, font: MacScreenType.caption, ink: \.secondary, wraps: true, alignment: .right, width: 260)
            reason.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
            reason.setAccessibilityIdentifier("macScreen.home.\(unavailable.id).\(device.name)")
            views.append(reason)
        }
        if reachable, device.macScreenShared, device.access.allowsRequests {
            let id = device.id
            views.append(MacScreenButton(L.t("macScreen.hub.view", "View Only"), id: "macScreen.home.view.\(device.name)") { [weak self] in
                self?.actions.openDevice(id, .view)
            })
            views.append(MacScreenButton(L.t("macScreen.hub.control", "Full Control"), role: startShows ? .plain : .primary,
                                         id: "macScreen.home.control.\(device.name)") { [weak self] in
                self?.actions.openDevice(id, .full)
            })
            if startShows { views.append(setupControls.startButton(device, compact: false)) }
            let more = MacScreenMenuButton(symbol: "ellipsis.circle", accessibilityTitle: nil, id: "macScreen.home.more.\(device.name)")
            more.makeMenu = { [weak self] in self?.moreMenu(id, setup: menuSetup ? device : nil) ?? NSMenu() }
            views.append(more)
        } else {
            if device.access.allowsRequests {
                let view = MacScreenButton(L.t("macScreen.hub.view", "View Only"), id: "macScreen.home.view.\(device.name)") {}
                view.isEnabled = false
                let control = MacScreenButton(L.t("macScreen.hub.control", "Full Control"), role: startShows ? .plain : .primary,
                                              id: "macScreen.home.control.\(device.name)") {}
                control.isEnabled = false
                views.append(view)
                views.append(control)
                if startShows { views.append(setupControls.startButton(device, compact: false)) }
            }
            if menuSetup {
                let more = MacScreenMenuButton(symbol: "ellipsis.circle", accessibilityTitle: nil, id: "macScreen.home.more.\(device.name)")
                more.makeMenu = { [weak self] in self?.setupControls.menu(device) ?? NSMenu() }
                views.append(more)
            }
        }
        let stack = MacScreenStack.make(.horizontal, spacing: 12, alignment: .centerY, views,
                                        insets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
        // The run's checklist goes under the row, from the name's edge (the separators' inset).
        let body = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading)
        MacScreenStack.addFullWidth(stack, to: body)
        if let run = setup.run {
            let list = setupControls.checklist(run, device: device)
            let inset = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading, [list],
                                            insets: NSEdgeInsets(top: 0, left: 50, bottom: 12, right: 14))
            list.widthAnchor.constraint(equalTo: inset.widthAnchor, constant: -64).isActive = true
            MacScreenStack.addFullWidth(inset, to: body)
        }
        let row = MacScreenRowView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            body.topAnchor.constraint(equalTo: row.topAnchor),
            body.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            // The name and status lines keep the row's 10-point padding above and below them, as the
            // SwiftUI row's did: a centered stack alone sizes the row to its buttons and lets the
            // two lines run into the padding (a row 4 points shorter than before the port).
            labels.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 10),
            labels.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -10),
        ])
        if reachable, device.macScreenShared, device.access.allowsRequests {
            let id = device.id
            row.onDoubleClick = { [weak self] in self?.actions.openDevice(id, nil) }
        }
        return row
    }

    /// The row's More menu: open in a new tab, or ask the host for access.
    private func moreMenu(_ id: String, setup device: MacScreenHomeSnapshot.Device? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let device {
            menu.addItem(setupControls.menuItem(device))
            menu.addItem(.separator())
        }
        menu.addItem(NSMenuItem.macScreen(L.t("macScreen.home.openViewNewTab", "View Only in New Tab")) { [weak self] in
            self?.actions.openDeviceInNewTab(id, .view)
        })
        menu.addItem(NSMenuItem.macScreen(L.t("macScreen.home.openControlNewTab", "Full Control in New Tab")) { [weak self] in
            self?.actions.openDeviceInNewTab(id, .full)
        })
        menu.addItem(.separator())
        // Only the host sets access to itself: from here this Mac asks, and the
        // host's prompt offers Always Allow.
        let ask = NSMenu()
        ask.autoenablesItems = false
        ask.addItem(NSMenuItem.macScreen(L.t("macScreen.hub.view", "View Only")) { [weak self] in self?.actions.openDevice(id, .view) })
        ask.addItem(NSMenuItem.macScreen(L.t("macScreen.hub.control", "Full Control")) { [weak self] in self?.actions.openDevice(id, .full) })
        let request = NSMenuItem(title: L.t("macScreen.home.requestAccess", "Ask for Access"), action: nil, keyEquivalent: "")
        request.submenu = ask
        menu.addItem(request)
        return menu
    }
}
