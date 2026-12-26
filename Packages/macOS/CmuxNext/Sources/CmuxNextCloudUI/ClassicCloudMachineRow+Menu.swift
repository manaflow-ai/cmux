import AppKit

/// A machine's menu and a port's, in classic cmux's order. Each row sends the action its click in the pane would.
extension ClassicCloudMachineRow {
    func contextMenu() -> NSMenu {
        let menu = NSMenu(), details = machine.details, can = details.capabilities
        menu.autoenablesItems = false
        add(machine.isPinned ? ClassicCloudStrings.unpin : ClassicCloudStrings.pin, .pin(!machine.isPinned), to: menu)
        if machine.moves.up { add(ClassicCloudStrings.moveUp, .move(-1), to: menu) }
        if machine.moves.down { add(ClassicCloudStrings.moveDown, .move(1), to: menu) }
        menu.addItem(.separator())

        add(ClassicCloudStrings.open, .open, to: menu)
        add(ClassicCloudStrings.newWorkspace, .newWorkspace, to: menu)
        if details.isDesktop { add(ClassicCloudStrings.openDesktop, .desktop, to: menu) }
        add(ClassicCloudStrings.openFullClient, .fullClient, to: menu)
        menu.addItem(.separator())

        if can?.sizing == true { menu.addItem(resizeItem()) }
        add(ClassicCloudStrings.networkMenu, .network, to: menu)
        // Only when the server reports the setting: an older one has no route for it.
        if let updates = details.agentUpdates {
            add(ClassicCloudStrings.keepAgentsUpdated, .keepAgentsUpdated(updates != "latest"), to: menu).state = updates == "latest" ? .on : .off
        }
        add(ClassicCloudStrings.refresh, .refresh, to: menu)
        menu.addItem(.separator())

        add(ClassicCloudStrings.renameMenu, .rename, to: menu)
        if machine.state == .paused {
            add(ClassicCloudStrings.resume, .open, to: menu)
        } else {
            add(ClassicCloudStrings.pause, .pause, to: menu)
            if can?.restart == true { add(ClassicCloudStrings.restart, .restart, to: menu) }
        }
        if let address = details.privateAddress { add(ClassicCloudStrings.copyAddress, .copy(address), to: menu) }
        add(ClassicCloudStrings.status, .status, to: menu)
        if can?.snapshot == true { add(ClassicCloudStrings.checkpoint, .checkpoint, to: menu) }
        if can?.fork == true { add(ClassicCloudStrings.fork, .fork, to: menu) }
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

    func portMenu(_ port: Int) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        add(ClassicCloudStrings.open, .openPort(port), to: menu)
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
