import CmuxNextActions
import Foundation

extension AgentPaneModel {
    /// The app actions any agent tab may run: the location row's SSH…, New Cloud Machine and Open
    /// Cloud…, which opens the Cloud page at its storefront (`#/get`: the plan's sizes; the pane
    /// knows no plan), Connect Phone…, which opens Settings > Accounts > iPhone, Add Machine… (the Add
    /// Device card: a computer on the tailnet or in ~/.ssh/config, enrolled with its daemon kept
    /// current, or a new Cloud VM), and a started chat's Move to Cloud and Bring Back Local (the tab
    /// menu's same actions, on this tab), and the signed-out picker's Sign in for Cloud
    /// (`palette.auth.signIn`: it signs in and creates no machine). webviews environments.ts
    /// CONNECT_ACTIONS names the same eight. Also the machine header's Reconnect (`machine.reconnect`), which the host runs on
    /// this tab's own machine only (the strip's red machine, picked).
    static let connectActions: Set<String> = [
        "remote.connect", "newCloudMachine", "palette.openCloudPane", "palette.mobileConnect", "device.add", "cloudMove",
        "cloudBringBack", "machine.reconnect", "palette.auth.signIn",
    ]
    /// Connect actions that provision billable Cloud VMs, move local chats/repos off-device,
    /// reconnect/wake remote machines, or initiate browser OAuth sign-in: these keep the
    /// user-gesture gate; the remaining connect actions only open in-app UI/sheets.
    static let gatedConnectActions: Set<String> = [
        "newCloudMachine", "cloudMove", "cloudBringBack", "palette.auth.signIn", "machine.reconnect",
    ]
    /// The arguments a connect action runs with.
    static let connectArguments: [String: [String: String]] = ["palette.openCloudPane": ["route": "/get"]]
    /// The command palette pages any agent tab may open: the chats page (Show all, the + menu's
    /// Search chats) and the History search page (the + menu's Search pages). They open the app's own
    /// palette, as Cmd-K does, so they need no gesture credit.
    static let paletteActions: Set<String> = [searchChatsAction, "history.search"]
    static let searchChatsAction = "agentPane.searchChats"
    /// The chats page's argument that has its pick take the tab it was asked from (`/resume`).
    public static let resumesHereArgument = "resumesHere"
    /// The chat folder's actions (the "..." menu's Folder ▸, Session Info, the changed-files card, the worktree
    /// pill): Open in Editor, Open In ▸, Reveal in Finder, Open Terminal Here, Copy Path, on this tab's chat. They
    /// open another app, a tab or write the clipboard, so each spends the person's gesture.
    static let folderActions: Set<String> = [
        "agentPane.openCwdInEditor", "agentPane.openCwdInApp", "agentPane.revealCwdInFinder", "agentPane.openCwdInTerminal",
        "agentPane.copyCwdPath",
    ]
    /// The folder actions that take an `app`: an editor id of the table (cmux-agent-pane-policy page_request.rs `is_editor_id`).
    static let editorActions: Set<String> = ["agentPane.openCwdInEditor", "agentPane.openCwdInApp"]
    /// New Cloud Chat from a started chat's `/side --on cloud` or `/cd --on cloud` (webviews
    /// commandPlace.ts). It opens a tab, so it spends the person's gesture; its `handoff` is the page's
    /// one-time token, handed to the new tab's page unread (the page keeps what it names).
    static let cloudStartActions: Set<String> = ["palette.newCloudChat"]
    /// The chat menu's Switch to Terminal on half of a terminal and chat pair (``AgentPaneHeaderHooks/switchesToTerminal``,
    /// user 2026-11-20): the app's Toggle Terminal and Chat on this tab, the tab right-click's same row.
    static let terminalSwitchActions: Set<String> = ["palette.toggleTerminalChat"]
    /// Set Up Computer Use from the chat's "Computer use is not set up" notice (`@computer-use`,
    /// ``AgentPaneComputerUseState``). It opens the onboarding step, so it spends the person's key press or click from
    /// just now (``AgentPaneUserGestures/consumeFreshGesture()``), never the generic half-minute credit.
    static let setupActions: Set<String> = [AgentPaneComputerUseState.setupAction]

    /// The chat header's place controls (cloud/auto/evacuate): Local, Cloud and Auto (`chatPlace.set` with a `mode`), Cancel and Retry of the
    /// move the chat shows (`chatMove.cancel`, `chatMove.retry`) and Evacuate to Cloud. The app's Rust decides each; they move chats, so
    /// they need the person's gesture.
    /// Keep Running (`chatPriority.set` with a `priority`, high or normal) is one of them: it can move the chat when this Mac goes away.
    static let placeActions: Set<String> = ["chatPlace.set", "chatPriority.set", "chatMove.cancel", "chatMove.retry", "cloudEvacuate", "cloudEvacuate.cancel", "cloudBringBackAll"]

    /// A model the person cannot use (Leo 2026-10-26: "if user picks a model they don't have api key,
    /// we offer them to add credits or add their own api key"): Add Credits… takes the one paid-plan
    /// path (``UpgradeToPro``) as the model router's paywall, with its fixed `source`. webviews
    /// accessOffer.ts ACCESS_ACTIONS names the same one. It opens app UI, so it needs the person's gesture.
    static let accessActions: Set<String> = ["palette.pro.upgrade"]
    /// The arguments an access action runs with; the page names none.
    static let accessArguments: [String: [String: String]] = ["palette.pro.upgrade": ["source": "inference"]]
    /// Connect GitHub from a chat's card (webviews githubConnect.ts; Leo, 2026-11-10: "Just as few
    /// hurdles to jump through as possible"): the app's `accounts.githubConnect`, with the failed
    /// call's repository and the chat's link. It opens GitHub's page, so it needs the person's gesture.
    static let githubActions: Set<String> = ["accounts.githubConnect"]
    /// The model picker's "Set up more for Cloud…" row with Cloud picked (webviews cloudPickerEntries.ts, cmux#51731):
    /// the app's Open Settings on Settings > Cloud (`#/settings/cloud`, DeepLink.cloudRoute), where more ways to reach models on Cloud are set up. The page names no
    /// section; the app fixes it.
    static let settingsActions: Set<String> = ["openSettings"]
    /// The arguments a settings action runs with: Settings > Cloud unless the page names one of ``settingsSections``.
    static let settingsArguments: [String: [String: String]] = ["openSettings": ["route": "#/settings/cloud"]]
    /// The Settings pages a page may name for `openSettings` (`section`), each the route it opens; any other name opens
    /// Settings > Cloud, so the route stays the app's. The composer's Cloud options open Projects & Setup (Environment
    /// variables), Settings > Cloud (Snapshot > Open Settings), Connections (MCP servers > Manage) and Machines' default
    /// Cloud size (Change default size…) through it.
    static let settingsSections: [String: String] = [
        "cloud": "#/settings/cloud",
        "projects": "#/settings/projects",
        "connections": "#/settings/integrations",
        "machineSize": "#/settings/machines?focus=cloud.defaultMachineSize",
    ]
    /// The Settings pages that open on one Cloud environment the page names (`environment`, the page's own focus,
    /// `?focus=<id>`): Projects & Setup, from the composer's Cloud options > Environment variables. Only an id that
    /// is a plain token goes into the route; anything else opens the page on its Default.
    static let settingsEnvironmentSections: Set<String> = ["projects"]

    /// `route` with `environment` as its focus, for a section that opens on one environment and an id that is
    /// a plain token; else `route` as it is.
    static func settingsRoute(_ route: String, section: String, environment: String?) -> String {
        guard settingsEnvironmentSections.contains(section), let environment, (1...128).contains(environment.count),
              environment.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return route }
        return "\(route)?focus=\(environment)"
    }

    /// `action.run` from the page. Any agent tab may open the New Tab
    /// page (a blank chat's New), the command palette's chats page ("Show all", decision K1), and the
    /// location row's SSH and cmux Cloud connect flows (Lawrence 2026-10-06: "I cannot click on cmux
    /// Cloud SSH"). Integrate a harness is the page's own Harnesses page (cx-uj5g8).
    /// A connect flow opens app UI, so it uses the user's fresh gesture in the pane (the grant
    /// credit, as Choose Folder…); page script cannot make one. The native creation handler owns
    /// sign-in and its continuation. An action the app did not run (turned off, or not for this tab)
    /// is an `unavailable` failure, so the page can say so, with the app's reason when it gave one
    /// (``AgentPaneActionRun/refused(_:)``); one that ran and then stopped reports itself in the app
    /// (its own toast).
    func runAction(_ id: String, session: String? = nil, environment: String? = nil, handoff: String? = nil, app: String? = nil,
                   repo: String? = nil, returnTo: String? = nil, org: String? = nil, mode: String? = nil,
                   queued: Int? = nil, hasDraft: Bool? = nil, sessions: [String]? = nil, priority: String? = nil,
                   section: String? = nil) -> [String: Any] {
        let screenShare = id == "session.screenShare"
        let supported = id == "newTab.page" || Self.paletteActions.contains(id) || Self.connectActions.contains(id)
            || Self.accessActions.contains(id) || Self.cloudStartActions.contains(id)
            || Self.terminalSwitchActions.contains(id) || Self.folderActions.contains(id) || Self.placeActions.contains(id)
            || Self.setupActions.contains(id) || screenShare || Self.githubActions.contains(id) || Self.settingsActions.contains(id)
        guard supported, let onRunAction else {
            return Self.unsupported("action.run")
        }
        // Bound to the chat whose menu offered it: a tab that shows another chat by now runs nothing.
        if let session, header?.showsChat(session) != true {
            return Self.refused("This chat is no longer shown.")
        }
        // Keep user-gesture gating for actions that share the Mac's screen, trigger OS permission
        // onboarding, provision billable Cloud VMs, move/evacuate local chats off-device, open
        // external apps/clipboard/checkout/OAuth flows, or spin up new Cloud chats; pure in-app UI
        // navigation (New Tab, Command Palette, Settings, Switch to Terminal, in-app connect sheets)
        // runs without consuming a single-use gesture credit.
        let requiresGesture = screenShare || Self.setupActions.contains(id) || Self.gatedConnectActions.contains(id)
            || Self.folderActions.contains(id) || Self.accessActions.contains(id) || Self.cloudStartActions.contains(id)
            || Self.placeActions.contains(id) || Self.githubActions.contains(id)
        if requiresGesture {
            let granted = Self.setupActions.contains(id) ? transport.gestures.consumeFreshGesture() : transport.gestures.consume()
            if !granted { return Self.transportFailure(.gestureRequired) }
        }
        var arguments = Self.connectArguments[id] ?? Self.accessArguments[id] ?? Self.settingsArguments[id] ?? [:]
        if Self.settingsActions.contains(id), let section, let route = Self.settingsSections[section] {
            arguments["route"] = Self.settingsRoute(route, section: section, environment: environment)
        }
        if screenShare || Self.placeActions.contains(id), let session { arguments["session"] = session }
        // `/resume` names the chat it was typed in: the chat picked opens in that chat's tab. Every other
        // search (Show all, the + menu) names none and opens its pick through the app's Open Chat path.
        if id == Self.searchChatsAction, session != nil { arguments[Self.resumesHereArgument] = "true" }
        if let mode { arguments["mode"] = mode }
        if let priority { arguments["priority"] = priority }
        if let queued { arguments["queued"] = String(queued) }
        if let hasDraft { arguments["hasDraft"] = String(hasDraft) }
        if let environment { arguments["environment"] = environment }
        if let handoff { arguments["handoff"] = handoff }
        if let app, Self.editorActions.contains(id) { arguments["app"] = app }
        // The named chats (a chat-list row, Evacuate's selection), comma-joined as the app's handlers read them.
        if let sessions, Self.placeActions.contains(id) { arguments["sessions"] = sessions.joined(separator: ",") }
        if Self.githubActions.contains(id) {
            if let repo { arguments["repo"] = repo }
            // `settings_ask`'s card for an org (connection:github:ORG): GitHub's page opens for it.
            if let org, repo == nil { arguments["org"] = org }
            // Only a link this build opens, carrying nothing it would ignore: GitHub's return comes
            // back to this chat, nowhere else.
            if let returnTo, let scheme = linkScheme, let url = URL(string: returnTo),
               DeepLink.read(url, scheme: scheme)?.ignoredParameters.isEmpty == true {
                arguments["returnTo"] = returnTo
            }
        }
        switch onRunAction(id, arguments) {
        case .ran: return AgentPaneReply.success()
        case .refused(let reason): return Self.refused(reason)
        case .notRun: return AgentPaneReply.failure(code: "unavailable", message: "The app did not run \(id).")
        }
    }

    /// An `unavailable` failure that carries the reason the person reads (`details.reason`): the page's
    /// toast says it (webviews actionRefusal.ts), never a generic "couldn't start".
    static func refused(_ reason: String) -> [String: Any] {
        AgentPaneReply.failure(code: "unavailable", message: reason, details: ["reason": reason], retryable: false, origin: "native")
    }
}

/// What the app did with a page's `action.run`: ran it; refused it with the reason the person reads
/// (Move to Cloud on a chat with no first message: "Send a first message, then move this chat."); or
/// did not run it with no reason to give (turned off, not for this tab).
public enum AgentPaneActionRun: Equatable, Sendable {
    case ran
    case refused(String)
    case notRun
}
