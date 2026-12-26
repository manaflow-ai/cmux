import AppKit
import CmuxNextActions

/// The menus of a machine and its rows, in classic cmux's words and order. Each row sends the action its click in the pane would.
extension ClassicCloudMachineRow {
    func contextMenu() -> NSMenu {
        let menu = NSMenu(), details = machine.details
        menu.autoenablesItems = false
        add(machine.isPinned ? ClassicCloudStrings.unpin : ClassicCloudStrings.pin, .pin(!machine.isPinned), to: menu)
        if machine.moves.up { add(ClassicCloudStrings.moveUp, .move(-1), to: menu) }
        if machine.moves.down { add(ClassicCloudStrings.moveDown, .move(1), to: menu) }
        menu.addItem(.separator())

        add(ClassicCloudStrings.openShell, .newTerminal, to: menu)
        add(ClassicCloudStrings.newWorkspace, .newWorkspace, to: menu)
        if details.isDesktop { add(ClassicCloudStrings.openDesktop, .desktop, to: menu) }
        add(ClassicCloudStrings.openFullClient, .fullClient, to: menu)
        menu.addItem(.separator())

        if details.canResize { menu.addItem(resizeItem()) }
        add(ClassicCloudStrings.networkMenu, .network, to: menu)
        // Only when the server reports the setting: an older one has no route for it.
        if let updates = details.agentUpdates {
            let item = add(ClassicCloudStrings.keepAgentsUpdated, .keepAgentsUpdated(updates != "latest"), to: menu)
            item.state = updates == "latest" ? .on : .off
            item.toolTip = ClassicCloudStrings.agentUpdatesHelp
        }
        add(ClassicCloudStrings.refresh, .refresh, to: menu)
        menu.addItem(.separator())

        add(ClassicCloudStrings.renameMenu, .rename, to: menu)
        if machine.state == .paused {
            add(ClassicCloudStrings.resume, .open, to: menu)
        } else {
            add(ClassicCloudStrings.pause, .pause, to: menu)
            if details.canRestart { add(ClassicCloudStrings.restart, .restart, to: menu) }
        }
        if let address = details.privateAddress { add(ClassicCloudStrings.copyAddress, .copy(address), to: menu) }
        add(ClassicCloudStrings.status, .status, to: menu)
        if details.canCheckpoint { add(ClassicCloudStrings.checkpoint, .checkpoint, to: menu) }
        if details.canFork { add(ClassicCloudStrings.fork, .fork, to: menu) }
        menu.addItem(.separator())
        add(ClassicCloudStrings.deleteMenu, .delete, to: menu)
        return menu
    }

    /// Resize ▸ Disk, CPU, Memory: only growth, and only what the plan and its pool still allow is enabled.
    private func resizeItem() -> NSMenuItem {
        let sizes = NSMenu()
        sizes.autoenablesItems = false
        for (title, steps) in [(ClassicCloudStrings.increaseDisk, ClassicCloudResize.disks), (ClassicCloudStrings.increaseCPU, ClassicCloudResize.cpus),
                               (ClassicCloudStrings.increaseMemory, ClassicCloudResize.memories)] {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for step in steps {
                add(step.title, .resize(step), to: menu).isEnabled = step.isAllowed(from: machine.details.size, limits: machine.limits, isRunning: machine.state != .paused)
            }
            sizes.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        }
        let item = NSMenuItem()
        item.title = ClassicCloudStrings.resize
        item.submenu = sizes
        return item
    }

    func workspaceMenu(_ id: String) -> NSMenu {
        let menu = NSMenu()
        add(ClassicCloudStrings.openWorkspace, .show(id), to: menu)
        add(ClassicCloudStrings.newTerminalHere, .newTerminalIn(id), to: menu)
        menu.addItem(.separator())
        add(ClassicCloudStrings.renameMenu, .perform("renameWorkspace", .workspace(id)), to: menu)
        add(ClassicCloudStrings.copyWorkspaceID, .copy(id), to: menu)
        menu.addItem(.separator())
        add(ClassicCloudStrings.closeWorkspace, .perform("closeWorkspace", .workspace(id)), to: menu)
        return menu
    }

    func tabMenu(_ id: String) -> NSMenu {
        let menu = NSMenu()
        add(ClassicCloudStrings.open, .showTab(id), to: menu)
        menu.addItem(.separator())
        add(ClassicCloudStrings.copySurfaceID, .copy(id), to: menu)
        menu.addItem(.separator())
        // A page of the window's own goes by its title.
        if !machine.workspaces.contains(where: { $0.tabs.contains { $0.id == id && $0.isWindowOwn } }) { add(ClassicCloudStrings.renameMenu, .perform("renameTab", .tab(id)), to: menu) }
        add(ClassicCloudStrings.closeTab, .perform("closeTab", .tab(id)), to: menu)
        return menu
    }

    /// The menu of Ports, Terminals, Displays and Resources, and of the open one's empty rows.
    func tabsMenu() -> NSMenu {
        let menu = NSMenu()
        add(ClassicCloudStrings.newTerminal, .newTerminal, to: menu)
        if machine.tabs.canStartDisplay, !machine.tabs.isStartingDisplay { add(ClassicCloudStrings.newDisplay, .newDisplay, to: menu) }
        add(ClassicCloudStrings.refresh, .refreshTabs, to: menu)
        return menu
    }

    func displayMenu(_ number: Int) -> NSMenu {
        let menu = NSMenu()
        addPlaces(to: menu) { .display(number, $0) }
        menu.addItem(.separator())
        add(ClassicCloudStrings.copyLink, .copyDisplayLink(number), to: menu)
        return menu
    }

    /// Open, Open in New Tab and Open in New Pane.
    private func addPlaces(to menu: NSMenu, _ open: (ClassicCloudPlace) -> Action) {
        add(ClassicCloudStrings.open, open(.browser), to: menu)
        add(ClassicCloudStrings.openInNewTab, open(.tab), to: menu)
        add(ClassicCloudStrings.openInNewPane, open(.pane), to: menu)
    }

    func portMenu(_ port: Int) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        addPlaces(to: menu) { .openPort(port, $0) }
        menu.addItem(.separator())
        add(ClassicCloudStrings.copyLink, .copyPortLink(port), to: menu)
        if let address = machine.details.privateAddress {
            add(ClassicCloudStrings.copyPrivateURL, .copy("http://\(address.contains(":") ? "[\(address)]" : address):\(port)/"), to: menu)
        }
        add(ClassicCloudStrings.copyPort, .copy(String(port)), to: menu)
        return menu
    }

    @discardableResult
    private func add(_ title: String, _ action: Action, to menu: NSMenu) -> NSMenuItem {
        let run = #selector(runItem)
        let item = menu.addItem(withTitle: title, action: run, keyEquivalent: "")
        item.target = self
        item.representedObject = action
        return item
    }

    @objc private func runItem(_ item: NSMenuItem) {
        if let action = item.representedObject as? Action { send(action) }
    }
}
