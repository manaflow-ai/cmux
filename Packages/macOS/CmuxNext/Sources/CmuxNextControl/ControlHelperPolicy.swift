import CmuxNextSettings
import Foundation

/// What a helper app may ask of the control socket at each level (plans/cmux-next/helper-access-DESIGN.md).
///
/// SECURITY: this runs on every request of a connection the kernel says is a helper's, before the router. Three rules:
///
/// - **Fail closed.** A method with no class here is refused. ``methods`` names every method the app registers, and a
///   test fails when one is missing (`ControlHelperPolicyTests`), so a new method is a decision, never a default.
/// - **Person-only stays person-only at every level** (``Class/never``): answering cmux's consent cards and requests,
///   credentials (cookies, passkeys, keys, tokens, sign-in hand-offs), which build runs, and other helpers' pictures
///   and text. Adding a helper, or raising a helper's level, is not here: those methods only ask the person on cmux's
///   card, which takes nothing but their own click.
/// - **A level is a ceiling.** `see` reads the layout; `control` is the rest.
///
/// It is not a sandbox. A helper is an app running as the person; this is what cmux itself hands it.
enum ControlHelperPolicy {
    enum Class: Sendable, Equatable {
        /// Allowed at `see` and `control`.
        case see
        /// Allowed at `control`.
        case control
        /// Refused at every level: only a person may.
        case never
    }

    /// The class of `method`; nil for one this table does not know, which is refused.
    static func classification(_ method: String) -> Class? {
        // DEV builds' diagnostics drive panes and read their state as tests do: never a helper's.
        if ControlRouter.isDebugMethod(method) { return .never }
        return methods[method]
    }

    /// The refusal of `request` from a helper at `access`; nil when it may run.
    static func refusal(_ request: ControlRequest, access: ControlHelperAccess) -> ControlError? {
        guard let needed = classification(request.method) else {
            return ControlError(code: "helper_access",
                                message: "\(request.method) is not open to helper apps",
                                data: ["method": .string(request.method), "unclassified": true])
        }
        switch needed {
        case .never: return personOnly(request.method)
        case .control where access < .control: return needs(.control, has: access, request.method)
        case .see, .control: break
        }
        // An action run reaches every action: the ones only a person may run stay theirs.
        for action in actions(in: request) where isPersonOnlyAction(action) { return personOnly(action) }
        return nil
    }

    /// The refusal of a v1 text line from a helper: only the liveness and sign-in probes the CLI sends are answered.
    static func refusal(textVerb verb: String) -> ControlError? {
        ["ping", "auth"].contains(verb) ? nil
            : ControlError(code: "helper_access", message: "helper apps use JSON requests; \(verb) is not open to them")
    }

    static func personOnly(_ name: String) -> ControlError {
        ControlError(code: "person_only", message: "Only a person in cmux can do this (\(name)); a helper app never can",
                     data: ["method": .string(name)])
    }

    static func needs(_ needed: ControlHelperAccess, has: ControlHelperAccess, _ method: String) -> ControlError {
        ControlError(code: "helper_access",
                     message: "\(method) needs \(needed.rawValue) access; this helper app has \(has.rawValue)",
                     data: ["method": .string(method), "needs": .string(needed.rawValue), "has": .string(has.rawValue)])
    }

    /// The actions `request` would run: `action.run`'s one, each op of an `action.batch`.
    static func actions(in request: ControlRequest) -> [String] {
        func name(_ params: [String: JSONValue]) -> String? {
            (params["action"] ?? params["id"] ?? params["cli_name"])?.stringValue
        }
        switch request.method {
        case "action.run", "action.describe": return name(request.params).map { [$0] } ?? []
        case "action.batch":
            guard case .array(let ops)? = request.params["ops"] else { return [] }
            return ops.compactMap { op in
                guard case .object(let members) = op else { return nil }
                return name(members)
            }
        default: return []
        }
    }

    /// Words in an action's id or command name that mark it as a person's: a credential (a secret, a cookie, a
    /// password, a key, a token), a consent (a permission, an approval, an allow), pairing another machine, a sign-in
    /// hand-off, installing an app, or choosing which build runs. Broad on purpose: a helper loses a harmless action
    /// before it gains a credential.
    ///
    /// An action has an id (`updates.installEarlierBuild`) and a command name (`settings install-earlier-nightly`),
    /// and the router takes either: each word here is matched with letters and digits alone, so it must be in both.
    static let personOnlyActionWords = ["secret", "cookie", "password", "passkey", "apikey", "token", "credential", "keychain",
                                        "permission", "approval", "allow", "pair", "handoff", "signin", "appinstall",
                                        "appchannel", "updatechannel", "installearlier", "rollback", "deviceadd", "transferlocal"]

    static func isPersonOnlyAction(_ action: String) -> Bool {
        let plain = String(action.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return personOnlyActionWords.contains { plain.contains($0) }
    }

    /// Every method the app registers on the control socket, with its class. `debug.*` is ``Class/never`` by
    /// ``classification(_:)``. Keep it sorted; a method missing here is refused to helpers, and fails the test.
    static let methods: [String: Class] = [
        "accounts.list": .control,
        "action.batch": .control,
        "action.describe": .see,
        "action.list": .see,
        "action.run": .control,
        "agent.acpmux": .control,
        "agent.chat.memory": .never,
        "agent.chat.perf": .never,
        "app.hangs": .never,
        "apps.views": .control,
        // The CLI's sign-in probe (answered before the router): it grants nothing.
        "auth.login": .see,
        "auth.status": .control,
        // A sign-in token.
        "auth.token": .never,
        "billing.checkout": .control,
        "billing.portal": .control,
        "billing.status": .control,
        "bookmark.importSources": .control,
        "bookmark.list": .control,
        "browser.extensions": .control,
        // Importing another browser's cookies and passwords is a consent the person gives.
        "browser.import_offer": .never,
        "browser.open_split": .control,
        "browser.page.cookies.clear": .never,
        "browser.page.cookies.get": .never,
        "browser.page.cookies.set": .never,
        "browser.page.download.wait": .control,
        "browser.page.downloads": .control,
        "browser.page.drag": .control,
        "browser.page.eval": .control,
        "browser.page.mirror": .control,
        "browser.page.passkey": .never,
        "browser.page.passkey_status": .never,
        "browser.page.right": .control,
        "browser.page.screenshot": .control,
        "browser.page.snapshot": .control,
        "browser.page.state": .control,
        "browser.page.tabs": .control,
        "browser.page.upload": .control,
        "browser.page.wait": .control,
        "browser.popups": .control,
        // A page's own permission prompts (camera, location): the person answers them.
        "browser.prompts": .never,
        "chat.capture.toChat": .never,
        "chat.composer.get": .control,
        "children.launches": .never,
        "cloud.environment.apply": .control,
        "cloud.machine_stream": .control,
        "cloud.machines": .control,
        "computer_use.status": .control,
        "context.keys": .see,
        // Joining another device to this cmux.
        "device.join_line": .never,
        // Opening another of the person's Macs asks its person.
        "machine.open": .never,
        "docks.state": .see,
        "errors.clear": .control,
        "errors.list": .control,
        // Change events; a stream ends when the helper's level changes.
        "events.stream": .control,
        "feed.cancel": .control,
        "feed.list": .control,
        // Allowing an agent's permission request.
        "feed.permission.reply": .never,
        "feed.question.reply": .control,
        "feed.request": .control,
        "feedback.submit": .control,
        "file.open": .control,
        "ghostty.diagnostics": .never,
        "history.list": .control,
        "input.clicks": .never,
        "keybinding.list": .see,
        "keybinding.resolve": .see,
        // A key request.
        "keys.request": .never,
        "machine.list": .see,
        "notifications.banners": .control,
        "notifications.open": .control,
        "notifications.request": .control,
        "notifications.status": .control,
        "palette.query": .control,
        // A palette row runs any action, named by its row and not by the action: a helper runs actions by name.
        "palette.run": .never,
        "palette.scopes": .control,
        "perf.probes.enable": .never,
        // macOS privacy permissions are asked for in cmux's name: the person starts that.
        "permissions.request": .never,
        "permissions.status": .control,
        // Answers a remote machine's request for this Mac.
        "remote.confirm": .never,
        "remote.machines": .control,
        "remote.ssh": .control,
        // These two only ask the person on cmux's card; nothing is added or widened without their click.
        "remoteLayer.helpers.access": .control,
        "remoteLayer.helpers.add": .control,
        "remoteLayer.helpers.check": .see,
        "remoteLayer.helpers.doctor": .control,
        "remoteLayer.helpers.folder": .control,
        "remoteLayer.helpers.list": .see,
        "remoteLayer.helpers.openable": .see,
        "remoteLayer.helpers.reload": .control,
        "remoteLayer.helpers.remove": .control,
        "remoteLayer.open": .control,
        "remoteLayer.quit": .control,
        "remoteLayer.restart": .control,
        // Another helper's picture and text are that app's content.
        "remoteLayer.shot": .never,
        "remoteLayer.state": .see,
        "remoteLayer.tree": .never,
        "renderers.list": .control,
        "renderers.profile": .control,
        "resources": .control,
        // Moving a signed-in session between machines.
        "session.transfer.complete": .never,
        "session.transfer.list": .never,
        "session.transfer.open": .never,
        "session.transfer.peers": .never,
        "session.transfer.pull": .never,
        "settings.get": .control,
        "settings.open": .control,
        // Settings only the person may change keep their own gate (`setting_user_only`: a sheet they answer).
        "settings.set": .control,
        "snapshot.get": .see,
        "system.capabilities": .see,
        "system.identify": .see,
        "system.ping": .see,
        "tab.focus": .control,
        "tabs.search": .control,
        "themes.reloads": .control,
        "updates.builds": .control,
        "updates.check": .control,
        "updates.highlights": .control,
        // Which build runs.
        "updates.rollback": .never,
        "updates.status": .control,
        "updates.switch_build": .never,
        "updates.test_feed": .never,
        "updates.web.apply": .never,
        "updates.web.check": .control,
        "updates.web.pieces.check": .control,
        "updates.web.rollback": .never,
        "updates.web.status": .control,
        "video.frames": .control,
        // A machine agent key.
        "vm.agent_key.create": .never,
        "window.record": .never,
    ]
}
