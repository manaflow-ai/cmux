import CmuxNextSettings
import Foundation

/// Which control requests are in the sensitive tier, and at what level. The tier is code: no setting, file or
/// request turns it off for a program (the person approves programs one by one on cmux's card), so editing cmux.json
/// cannot open it. `cmuxOnly` and `off` still decide who may connect at all.
///
/// Every method a router serves is either here (``methodNeeds``, ``parameterMethods``, ``actionMethods``) or listed
/// as reviewed (``reviewed``); a test fails for a registered method that is neither, and a method that is neither is
/// treated as ``ControlSensitiveUse/unreviewed`` for programs outside cmux.
public struct ControlSensitiveTier: Sendable {
    public init() {}

    /// Methods that are in the tier whatever their params.
    public static let methodNeeds: [String: ControlSensitiveNeed] = [
        // Script a page, or read what it shows: the page is signed in as the person.
        "browser.page.eval": .init(.browserPages, .outsideCallers),
        "browser.page.snapshot": .init(.browserPages, .outsideCallers),
        "browser.page.text": .init(.browserPages, .outsideCallers),
        "browser.page.value": .init(.browserPages, .outsideCallers),
        // Cookies and site storage: reading them is asked of every program, as automation never gets a person's
        // cookies in Chrome; changing them only of programs outside cmux.
        "browser.page.cookies.get": .init(.browserCookies, .allCallersExceptOwnCode),
        "browser.page.storage.get": .init(.browserCookies, .allCallersExceptOwnCode),
        "browser.page.cookies.set": .init(.browserCookies, .outsideCallers),
        "browser.page.cookies.clear": .init(.browserCookies, .outsideCallers),
        "browser.page.storage.set": .init(.browserCookies, .outsideCallers),
        "browser.page.storage.clear": .init(.browserCookies, .outsideCallers),
        // A file on this Mac, read by cmux for the caller.
        "browser.page.upload": .init(.localFiles, .outsideCallers),
        "video.frames": .init(.localFiles, .outsideCallers),
        // The account's sign-in.
        "auth.token": .init(.accountSignIn, .allCallersExceptOwnCode),
        "auth.handoff.mint": .init(.accountSignIn, .outsideCallers),
        // Keys and join lines other machines use the account with.
        "vm.agent_key.create": .init(.cloudKeys, .outsideCallers),
        "device.join_line": .init(.cloudKeys, .outsideCallers),
        // Chats and terminals moved in from another cmux start their programs here.
        "session.transfer.pull": .init(.terminalCommands, .outsideCallers),
        "session.transfer.open": .init(.terminalCommands, .outsideCallers),
    ]

    /// Methods in the tier for some params only (`browser.page.wait` with a script of the caller's).
    public static let parameterMethods: Set<String> = ["browser.page.wait"]

    /// Methods that run actions: their actions decide (``actionNeeds(_:arguments:)``). `palette.run` forwards to
    /// `action.run` on the same connection, which is checked then.
    public static let actionMethods: Set<String> = ["action.run", "action.batch"]

    /// Actions in the tier, by id, with the argument that puts them there (nil: always).
    public static let actionNeeds: [String: (argument: String?, need: ControlSensitiveNeed)] = [
        "newTab": ("command", .init(.terminalCommands, .outsideCallers)),
        "terminal.sendText": (nil, .init(.terminalCommands, .outsideCallers)),
        "cloudExec": (nil, .init(.terminalCommands, .outsideCallers)),
        "resumeCommandSet": (nil, .init(.terminalCommands, .outsideCallers)),
        "resumeCommandEdit": (nil, .init(.terminalCommands, .outsideCallers)),
        "agent.harness.add": (nil, .init(.terminalCommands, .outsideCallers)),
        "remote.openRemote": ("cmd", .init(.terminalCommands, .outsideCallers)),
        "space.setDefaults": ("env", .init(.terminalCommands, .outsideCallers)),
        "cloudProvisionAPI": (nil, .init(.cloudKeys, .outsideCallers)),
        "cloudDeliverSecrets": (nil, .init(.secrets, .allCallersExceptOwnCode)),
        "agentPane.deliverSecrets": (nil, .init(.secrets, .allCallersExceptOwnCode)),
        "palette.toggleDictation": (nil, .init(.microphone, .allCallersExceptOwnCode)),
    ]

    /// Arguments that put an action in the tier besides its own (``actionNeeds``): an environment a new terminal
    /// starts with runs as much as a command does.
    static let extraArguments: [String: [String]] = ["newTab": ["env"]]

    /// Methods looked at and left out of the tier: they read cmux's own state, change cmux, or ask the person
    /// themselves (a key, a permission, a remote machine). A method registered with a name that is in no list is
    /// ``ControlSensitiveUse/unreviewed``.
    public static let reviewed: Set<String> = [
        "accounts.list", "action.describe", "action.list", "agent.acpmux", "agent.chat.memory", "agent.chat.perf",
        "app.hangs", "apps.views", "auth.handoff.redeem", "auth.session.request", "auth.status", "billing.checkout",
        "billing.portal", "billing.status", "bookmark.importSources", "bookmark.list", "browser.extensions",
        "browser.import_offer", "browser.open_link", "browser.open_split", "browser.page.back", "browser.page.check",
        "browser.page.click", "browser.page.close", "browser.page.download.wait", "browser.page.downloads",
        "browser.page.drag", "browser.page.fill", "browser.page.focus", "browser.page.forward", "browser.page.hover",
        "browser.page.insert_text", "browser.page.key", "browser.page.mirror", "browser.page.mouse",
        "browser.page.navigate", "browser.page.new_tab", "browser.page.passkey", "browser.page.passkey_status",
        "browser.page.press", "browser.page.reload", "browser.page.right", "browser.page.screenshot",
        "browser.page.scroll", "browser.page.scroll_into_view", "browser.page.select", "browser.page.select_tab",
        "browser.page.state", "browser.page.tabs", "browser.page.type", "browser.page.uncheck", "browser.page.wheel",
        "browser.popups", "browser.prompts", "chat.capture.toChat", "chat.composer.get", "children.launches",
        "cloud.apps", "cloud.automation", "cloud.environment.apply", "cloud.machine_stream", "cloud.machines",
        "computer_use.status", "context.keys", "docks.state", "errors.clear", "errors.list", "events.stream",
        "feed.cancel", "feed.list", "feed.permission.reply", "feed.question.reply", "feed.request", "feedback.submit",
        "file.open", "ghostty.diagnostics", "history.list", "input.clicks", "keybinding.list", "keybinding.remove",
        "keybinding.reset", "keybinding.resolve", "keybinding.set", "keys.request", "mac_screen.replay",
        "mac_screen.state", "machine.list", "notifications.banners", "notifications.open", "notifications.request",
        "notifications.status", "palette.query", "palette.run", "palette.scopes", "permissions.request",
        "permissions.status", "remote.confirm", "remote.machines", "remote.ssh", "remote_view.mode",
        "remote_view.state", "renderers.list", "renderers.profile", "session.transfer.complete",
        "session.transfer.list", "session.transfer.peers", "settings.get", "settings.open", "settings.reset",
        "settings.set", "settings.unset", "snapshot.get", "socket.approvals.list", "socket.approvals.revoke",
        "system.capabilities", "system.identify", "system.ping", "tab.focus", "tabs.search", "themes.reloads",
        "updates.builds", "updates.check", "updates.highlights", "updates.rollback", "updates.status",
        "updates.switch_build", "updates.test_feed", "updates.web.apply", "updates.web.check",
        "updates.web.pieces.check", "updates.web.rollback", "updates.web.status",
    ]

    /// Method families reviewed as a whole: performance probes; diagnostics (`debug.*`: most are DEBUG-only, and the
    /// few a release build serves (health, queue, hangs, feed, bookmarks, server reach, action budget) run no command
    /// and read no secret or page); and the any-content panes' own methods, which ask the person on their own card.
    public static let reviewedPrefixes = ["debug.", "perf.", "remoteLayer."]

    /// Whether `method` was looked at: in the tier, or reviewed and left out of it.
    public static func isClassified(_ method: String) -> Bool {
        methodNeeds[method] != nil || parameterMethods.contains(method) || actionMethods.contains(method)
            || reviewed.contains(method) || reviewedPrefixes.contains { method.hasPrefix($0) }
    }

    /// What `request` needs the person's yes for, most demanding level first; empty for an ordinary request.
    /// `catalog` resolves an action's name (a CLI name, an alias) to its id.
    public func needs(for request: ControlRequest, catalog: ControlCatalog) -> [ControlSensitiveNeed] {
        Self.needs(for: request, catalog: catalog)
    }

    static func needs(for request: ControlRequest, catalog: ControlCatalog) -> [ControlSensitiveNeed] {
        var found: [ControlSensitiveNeed] = []
        let method = request.method
        if let need = methodNeeds[method] {
            found.append(need)
        } else if method == "browser.page.wait" {
            if let script = request.params["function"]?.stringValue, !script.isEmpty { found.append(.init(.browserPages, .outsideCallers)) }
        } else if method == "action.run" {
            found += needs(ofAction: request.params, catalog: catalog)
        } else if method == "action.batch" {
            for op in request.params["ops"]?.arrayValue ?? [] {
                if let op = op.objectValue { found += needs(ofAction: op, catalog: catalog) }
            }
        } else if !isClassified(method) {
            found.append(.init(.unreviewed, .outsideCallers))
        }
        var seen = Set<ControlSensitiveNeed>()
        return found.filter { seen.insert($0).inserted }.sorted { $0.level > $1.level }
    }

    /// What one `action.run` (or `action.batch` op) needs.
    static func needs(ofAction params: [String: JSONValue], catalog: ControlCatalog) -> [ControlSensitiveNeed] {
        let given = (params["action"] ?? params["id"] ?? params["cli_name"])?.stringValue ?? ""
        let id = (try? ControlRouter.resolveAction(params, in: catalog))?.id ?? given
        guard let entry = actionNeeds[id] else { return [] }
        guard let argument = entry.argument else { return [entry.need] }
        let arguments = (params["args"] ?? params["arguments"])?.objectValue ?? [:]
        let wanted = Set(([argument] + (extraArguments[id] ?? [])).map(ControlRouter.foldedArgumentName))
        let present = arguments.filter { !$0.value.isNull && !($0.value.stringValue?.isEmpty ?? false) }.keys
        return present.contains { wanted.contains(ControlRouter.foldedArgumentName($0)) } ? [entry.need] : []
    }
}
