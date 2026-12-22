package import AppKit
import CmuxNextDesign
import CmuxNextActions

/// A machine menu shared by the native sidebar header, File menu and composer.
/// Key equivalents are intentionally left with cmux's normal action registry.
final class StudioCommands: NSObject, NSMenuDelegate {
    weak var device: StudioDevice?
    init(device: StudioDevice) { self.device = device }

    func install() {
        guard let bar = NSApp.mainMenu, bar.items.count > 1, let file = bar.items[1].submenu,
              file.items.allSatisfy({ $0.identifier?.rawValue != "cloud.device" }) else { return }
        let rows = [("New Cloud Terminal", "terminal", "terminal"), ("New Cloud Chat", "chat", "bubble.left")]
        var index = min(1, file.items.count)
        for (label, mode, icon) in rows {
            let item = NSMenuItem(title: label, action: #selector(run(_:)), keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier("cloud.new." + mode)
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            item.target = self
            item.representedObject = "new." + mode
            file.insertItem(item, at: index)
            index += 1
        }
        let parent = NSMenuItem(title: "Cloud", action: nil, keyEquivalent: "")
        parent.identifier = NSUserInterfaceItemIdentifier("cloud.device")
        parent.submenu = menu()
        file.insertItem(parent, at: index)
    }

    func menu() -> NSMenu {
        let menu = NSMenu(title: "Cloud")
        menu.autoenablesItems = false
        menu.delegate = self
        populate(menu)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) { populate(menu) }

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let device else { return }
        func add(_ label: String, _ action: String, icon: String? = nil, in parent: NSMenu? = nil,
                 checked: Bool = false, enabled: Bool = true) {
            let item = NSMenuItem(title:label, action:#selector(run(_:)), keyEquivalent:"")
            item.target = self
            item.representedObject = action
            item.isEnabled = enabled
            if checked { item.state = .on }
            if let icon { item.image = NSImage(systemSymbolName:icon, accessibilityDescription:nil) }
            (parent ?? menu).addItem(item)
        }
        func submenu(_ name: String) -> NSMenu {
            let item = NSMenuItem(title:name, action:nil, keyEquivalent:"")
            let child = NSMenu(title:name)
            child.autoenablesItems = false
            item.submenu = child
            menu.addItem(item)
            return child
        }
        let prefs = device.layout.preferences
        add("New Cloud Chat", "new.chat", icon:"bubble.left")
        add("New Cloud Terminal", "new.terminal", icon:"terminal")
        add("New Chat and Terminal", "new.both", icon:"rectangle.split.2x1")
        add("New Workspace on This Mac", "local", icon:"laptopcomputer")
        if device.host?.focusedDevicePane != nil {
            menu.addItem(.separator())
            add("New Chat in This Workspace", "tab.chat", icon:"bubble.left")
            add("New Terminal in This Workspace", "tab.terminal", icon:"terminal")
            add("Open a Port…", "tab.browser", icon:"globe")
            if let id = device.host?.focusedDeviceTab.flatMap(StudioKey.id), let terminal = device.terminals[id],
               terminal.state == .displaced { add("Reattach Terminal", "attach") }
        }
        if !device.layout.closed.isEmpty {
            let recent = submenu("Recently Closed")
            for i in device.layout.closed.indices.reversed().prefix(40) {
                let closed = device.layout.closed[i]
                guard let token = closed.token else { continue }
                let tab = closed.work.panes.lazy.compactMap { $0.tabs.first }.first
                let name = tab.map(device.title) ?? "Workspace"
                add("\(closed.work.caption)  ·  \(name)", "restore.\(token)", in:recent)
            }
        }
        if !device.history.threads.isEmpty {
            let history = submenu("Recent Chats")
            for t in device.history.threads.values.sorted(by: { $0.updated > $1.updated }).prefix(40) {
                let work = device.history.names[t.work] ?? t.agent.title
                add("\(work)  ·  \(String(t.title.prefix(68)))", "history.\(t.tab)", in:history)
            }
        }
        menu.addItem(.separator())
        let startup = submenu("Default Cloud Workspace")
        for mode in StudioMode.allCases { add(mode.title, "mode." + mode.rawValue, in:startup, checked:prefs.mode == mode) }
        add("Use Cloud for ⌘N on This Mac", "preferCloud", checked: prefs.preferCloud == true)
        let agents = submenu("Default Agent")
        for agent in StudioAgent.allCases { add(agent.title, "agent." + agent.rawValue, in:agents, checked:prefs.agent == agent) }
        let memory = submenu("Keep Previews in Memory")
        for n in [1,3,6,12] { add(n == 1 ? "1 preview" : "\(n) previews", "previews.\(n)", in:memory, checked:prefs.previews == n) }
        add("Prepare Spare Workspaces", "warm", checked:prefs.warm)
        add(prefs.template.isEmpty ? "Workspace Template…" : "Template · \(prefs.template)…", "template")
        menu.addItem(.separator())
        if !device.detail.isEmpty { add(device.detail, "", enabled:false) }
        if !device.pressure.isEmpty { add(device.pressure, "", enabled:false) }
        if device.accountRequest != nil { add("Cancel Sign-In", "cancelLogin") }
        else if device.link == .signin { add("Sign In with cmux…", "login") }
        else if !device.online { add("Reconnect", "retry") }
        else { add("Refresh Pool Status", "status"); add("Sign Out of Cloud on This Mac", "logout") }
    }

    @objc private func run(_ sender: NSMenuItem) {
        guard let device, let op = sender.representedObject as? String else { return }
        let parts = op.split(separator:".", maxSplits:1)
        let value = parts.count > 1 ? String(parts[1]) : ""
        guard device.host?.workspaceDeviceEnabled == true else { return }
        switch parts.first {
        case "local":
            device.host?.deviceLocalWorkspace()
        case "new":
            device.create(mode: StudioMode(rawValue:value))
        case "tab":
            if let pane = device.host?.focusedDevicePane, let kind = StudioKind(rawValue:value) {
                device.add(kind, in:pane)
            }
        case "attach":
            if let key = device.host?.focusedDeviceTab.flatMap(StudioKey.id), let terminal = device.terminals[key] {
                device.mount(terminal)
            }
        case "preferCloud":
            device.layout.preferences.preferCloud = device.layout.preferences.preferCloud != true
        case "mode":
            if let mode = StudioMode(rawValue:value) { device.layout.preferences.mode = mode }
            device.warm(force:true)
        case "agent":
            if let agent = StudioAgent(rawValue:value) { device.layout.preferences.agent = agent }
        case "previews":
            if let count = Int(value) { device.layout.preferences.previews = count; device.trimPages() }
        case "warm":
            device.layout.preferences.warm.toggle()
            device.warm(force:true)
        case "history": device.openChat(value)
        case "restore": device.reopen(token: value)
        case "template": template(device)
        case "retry": device.reconnect()
        case "login", "logout": device.account(op)
        case "cancelLogin": device.bridge.send(["op":"cancelLogin"])
        case "status": device.request("status")
        default: return
        }
        device.persist()
    }

    private func template(_ device: StudioDevice) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let dialog = CmuxDialogSpec(
            usesTransientMaterial: true, title: "Workspace template",
            lines: ["Choose a template for new cloud workspaces. Leave it blank for the pool default."],
            fields: [.text("template", initial: device.layout.preferences.template, label: "Template", placeholder: "Pool default")],
            buttons: [.cancel(), .ok("Save")], identifier: "cmux.device.template"
        )
        CmuxDialogCenter.shared.present(dialog, in: .window(window)) { [weak device] answer in
            guard let device, answer.button == "ok" else { return }
            let value = (answer.text("template") ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            guard StudioCreation.validTemplate(value) else {
                device.host?.refuseDeviceAction("Use up to 48 lowercase letters, digits or hyphens. Start with a letter.")
                return
            }
            device.layout.preferences.template = value
            device.persist()
            device.warm(force:true)
        }
    }
}

extension StudioDevice {
    package func machineMenu() -> NSMenu { menuTarget?.menu() ?? NSMenu() }

    func openChat(_ id: String) {
        guard let host, host.workspaceDeviceEnabled, host.deviceWindow(nil)?.incognito != true else { return }
        if let i = position(id) {
            let item = layout.works[i.w]
            host.showDeviceTab("tab_" + id, in: item.panes[i.p].key, workspace: item.key)
            return
        }
        if let token = layout.closed.last(where: { $0.tabs.contains(id) })?.token {
            reopen(token: token, selecting: id)
            return
        }
        guard let thread = history.threads[id] else { return }
        var chat = StudioTab(.chat, id:id, agent:thread.agent)
        chat.model = thread.model
        chat.mode = thread.mode
        chat.effort = thread.effort
        chat.sent = true
        if let w = layout.works.firstIndex(where: { $0.id == thread.work }) {
            layout.works[w].panes[0].tabs.append(chat)
            layout.works[w].panes[0].selection = id
            publish()
            openChat(id)
        } else {
            let pane = StudioPane(chat)
            let work = StudioWork(id:thread.work, name:history.names[thread.work] ?? "", template:"", panes:[pane], focused:pane.id)
            layout.works.append(work)
            reveal(work, in: host.deviceWindow(nil))
        }
    }
}
