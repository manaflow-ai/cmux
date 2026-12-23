import AppKit
import CmuxNextCompat
import CmuxNextWakeups

extension StudioDevice {
    @discardableResult func request(_ operation: String, work: String = "", tab: String = "",
                                   fields: StudioMessage = [:], then: ((StudioMessage) -> Void)? = nil) -> String {
        let id = StudioKey.make()
        guard online else {
            then?(["type":"error", "text":"Reconnect to continue.", "interrupted":true])
            return id
        }
        if let then { requests[id] = (tab, then) }
        var packet = fields
        packet["op"] = operation
        packet["request"] = id
        packet["work"] = work
        packet["tab"] = tab
        if !bridge.send(packet), let (_, done) = requests.removeValue(forKey: id) {
            done(["type": "error", "text": "Reconnect to continue."])
        }
        return id
    }

    func account(_ command: String) {
        guard accountRequest == nil, bridgeAlive, command == "login" || command == "logout" else { return }
        let id = StudioKey.make()
        accountRequest = id
        guard bridge.send(["op":command, "request":id]) else {
            accountRequest = nil
            return
        }
        detail = command == "login" ? "Confirm sign-in in your browser." : "Signing out…"
        refreshPages()
    }

    private func authorize(_ raw: String) {
        guard let address = URLComponents(string: raw), address.scheme == "https", address.host == "cmux.com",
              address.user == nil, address.password == nil, address.port == nil, address.fragment == nil,
              address.percentEncodedPath == "/handler/cli-auth-confirm",
              let items = address.queryItems, items.count == 1, items[0].name == "login_code",
              let code = items[0].value, !code.isEmpty, let url = address.url else {
            bridge.send(["op":"cancelLogin"])
            return
        }
        let original = accountRequest
        NSWorkspace.shared.openInBackground(url) { [weak self] opened in
            guard !opened, let self, self.accountRequest == original else { return }
            self.bridge.send(["op": "cancelLogin"])
        }
    }

    func receive(_ m: StudioMessage) {
        let type = m["type"] as? String ?? ""
        let req = m["request"] as? String ?? ""
        let id = m["tab"] as? String ?? ""
        let work = m["work"] as? String ?? ""
        let text = m["text"] as? String ?? ""
        switch type {
        case "device": restore(m); return
        case "saved":
            didSave(req)
            return
        case "authorize":
            if accountRequest == req { authorize(text) }
            return
        case "account", "signedOut":
            guard accountRequest == req else { return }
            accountRequest = nil
            if type == "signedOut" { disconnected(.signin, message:"Signed out. Drafts stay on this Mac.") }
            return
        case "offline":
            if m["state"] as? String == "missing" {
                helperRefusal = text
                return disconnected(.missing, message: text)
            }
            let reason = m["state"] as? String == "signin" || link == .signin ? Link.signin : link == .unpaired ? .unpaired : .offline
            disconnected(reason, message:text)
            return
        case "hello":
            guard !scope.isEmpty, link != .recovery, host?.workspaceDeviceEnabled == true else { return }
            link = .online
            detail = ""
            status(m)
            warm(force: true)
            request("list", fields:["limit":200])
            for terminal in terminals.values where terminal.state == .offline { mount(terminal) }
            for item in layout.works {
                for t in item.panes.flatMap(\.tabs) where t.pending != nil { reconcile(t.id) }
            }
            for page in pages.values { page.connect() }
            refreshPages()
            return
        case "status": status(m)
        case "offer":
            if online, layout.preferences.warm, let offer = StudioWarmFrame(m), offers.count < 12,
               !offers.contains(where: { $0.tab == offer.tab || $0.work == offer.work }) {
                offers.append(offer)
                prepareNextShell()
            }
            return
        case "withdrawOffer":
            offers.removeAll { $0.tab == id }
            prepareNextShell()
            return
        case "error":
            if saving?.id == req { saveFailed(req); return }
            if req == accountRequest { accountRequest = nil; detail = text; refreshPages(); return }
        default: break
        }
        guard online else { return }
        if type == "preview" || (type == "error" && pages[id] is StudioBrowserPage && requests[req] == nil) {
            pages[id]?.receivePreview(m)
            return
        }
        if !id.isEmpty, let terminal = terminals[id], terminal.work == work {
            if let elapsed = terminal.consume(m) { sample("shellConfirmed", elapsed) }
            launches.didReceive(terminal)
            if terminal.takeInputWarning() { host?.refuseDeviceAction("The shell changed. Unconfirmed input was discarded.") }
            if (type == "title" || type == "replay" || type == "foreground") && !text.isEmpty {
                let label = ["bash", "zsh", "fish", "sh", "/proc/self/exe"].contains(text) ? "Terminal" : String(text.prefix(120))
                if foreground[id] != label { foreground[id] = label; publish(save: false) }
            }
            if type == "exit" { foreground[id] = "Exited"; publish(save: false) }
            if type == "error", case .displaced = terminal.state { host?.refuseDeviceAction(text) }
            if type == "output" || type == "replayPart" || type == "replay" { return }
        }
        processChat(m)
        if let (_, done) = requests.removeValue(forKey: req) { done(m) }
        else if type == "error", !text.isEmpty, !id.isEmpty { problem(text, tab: id) }
    }

    private func status(_ m: StudioMessage) {
        guard let stats = m["stats"] as? StudioMessage else { return }
        let ready = stats["ready"] as? Int ?? 0, agents = stats["agents"] as? Int ?? 0, shells = stats["terminals"] as? Int ?? 0
        pressure = (stats["warnings"] as? [String] ?? []).joined(separator: " ")
        detail = "\(agents) active agents · \(shells) shells · \(ready) ready"
        refreshPages()
    }

    func warm(force: Bool = false) {
        guard online else { return }
        let preferences = layout.preferences
        if !preferences.warm {
            renewal.cancel()
            discardSpare()
            offers.removeAll()
            if force { request("releaseOffers") }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastIntent > 40 else { return }
        lastIntent = now
        // Renew a single device lease, independent of tab count, only
        // while an ordinary window can still use a prepared shell.
        renewal.schedule(after: .seconds(240)) { @MainActor [weak self] in
            guard let self, self.host?.canWarmWorkspace == true else { return }
            self.warm(force: true)
        }
        let shells = preferences.mode != .chat
        if force {
            if !shells { offers.removeAll() }
            offers.removeAll { $0.template != preferences.template }
            prepareNextShell()
        }
        request("warm", fields: ["shell": shells, "offer": shells, "limit": shells ? 3 : 1, "template": preferences.template])
    }

    func takeOffer() -> StudioWarmFrame? {
        guard layout.preferences.warm, online else { return nil }
        let now = Date().timeIntervalSince1970 * 1000
        while !offers.isEmpty {
            let frame = offers.removeFirst()
            if frame.template == layout.preferences.template, frame.expires > now + 1500,
               !layout.works.contains(where: { $0.id == frame.work }), tab(frame.tab) == nil { return frame }
        }
        return nil
    }

    package func makeTerminal(for key: String) -> StudioTerminal? {
        guard let id = StudioKey.id(key) else { return nil }
        let channel: StudioTerminal
        if let offer = spare?.offer, id == offer.tab {
            channel = StudioTerminal(work: offer.work, tab: id, template: offer.template, bridge: bridge)
        } else {
            guard let i = position(id) else { return nil }
            let work = layout.works[i.w]
            channel = StudioTerminal(work: work.id, tab: id, template: work.name.isEmpty ? work.template : "", bridge: bridge)
        }
        channel.onClose = { [weak self, weak channel] in
            guard let self, let channel, self.terminals[id] === channel else { return }
            self.launches.dismiss(channel)
            self.terminals[id] = nil
        }
        channel.onLag = { [weak self] in
            self?.host?.refuseDeviceAction("The terminal fell behind. Reopen it to load the current screen.")
        }
        terminals[id] = channel
        return channel
    }

    package func mount(_ terminal: StudioTerminal) {
        let channel = terminal
        if let offer = spare?.offer, offer.tab == channel.tab, offer.work == channel.work {
            channel.prime(offer)
            return
        }
        guard online else {
            channel.lostConnection()
            return
        }
        let gesture = gestures.removeValue(forKey: channel.tab)
        let offer = offersUsed.removeValue(forKey: channel.tab)
        channel.bind(bridge)
        let ready = channel.attach(start: gesture?.wall ?? 0, columns:nil, lines:nil,
                                   prepared:offer, presentationToken:gesture?.token)
        guard let gesture else { return }
        let both = position(channel.tab).map { layout.works[$0.w].panes.count > 1 } ?? false
        launches.observe(gesture, terminal:terminal, split:both, prepared:ready != nil)
    }
}
