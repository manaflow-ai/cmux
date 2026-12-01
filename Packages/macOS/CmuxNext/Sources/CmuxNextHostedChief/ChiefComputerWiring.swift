public import AppKit
public import CmuxNextActions
public import CmuxNextHomeEngine
import OSLog

/// What the Chief's computer wiring reads from the app (local Chiefs only; Cloud VMs removed).
@MainActor
public protocol ChiefComputerHost: AnyObject, Sendable {
    func chiefDisplayName(_ conversation: String) -> String
    var defaultChiefConversation: String? { get }
    var computerControl: ChiefComputerControlStore { get }
    var chiefBrainRoute: HomeChiefHostedEngine.Send { get }
    var registry: ActionRegistry { get }
    func chiefComputerPointerPainter(chief: @escaping () -> String) -> (CALayer) -> (CGPoint?) -> Void
    func chiefComputerControlSource(agent: String?, machine: String?) -> HomeChiefComputerControlSource?
    func showChiefSettings()
}

/// Local Chief computer wiring shared by the expanded page, settings popover, and chat popup.
@MainActor
public struct ChiefComputerWiring {
    public init() {}
    public static let toggleActionID: ActionID = "chief.toggleComputer"
    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "chief.computer")

    public static func computerKey(_ host: any ChiefComputerHost, _ conversation: String) -> String? {
        HomeChiefComputerRoute.localKey(conversation)
    }

    public static func source(host: any ChiefComputerHost, conversation: String) -> HomeChiefComputerSection.Source {
        let route = HomeChiefComputerRoute(
            agent: { [weak host] in host.flatMap { computerKey($0, conversation) } },
            send: ChiefComputerControlClient.feeding(host.chiefBrainRoute, into: host.computerControl)
        )
        return .init(
            paid: { true },
            chief: { [weak host] in host?.chiefDisplayName(conversation) ?? HomeStrings.chiefName },
            status: { await route.status() },
            screen: { await route.screen() },
            pointer: { nil },
            live: { nil }
        )
    }

    public static func wire(_ view: HomeChiefProfileView, host: any ChiefComputerHost, conversation: String) {
        view.computer.source = source(host: host, conversation: conversation)
        view.paid = { true }
        view.planError = { nil }
        view.onRetryPlan = { [weak view] in view?.refresh() }
        view.cloudChief = { false }
        view.onProvision = {}
        view.makeMachine = { throw CancellationError() }
        view.machineGone = { _ in false }
        view.name = { [weak host] in host?.chiefDisplayName(conversation) ?? HomeStrings.chiefName }
        view.onUpgrade = {}
        view.onMoveToCloud = { [weak host] in host?.showChiefSettings() }
    }

    public static func wirePage(_ view: HomeChiefProfileView, host: any ChiefComputerHost, conversation: String) {
        wire(view, host: host, conversation: conversation)
        view.control = host.chiefComputerControlSource(agent: computerKey(host, conversation), machine: nil)
        view.place = { HomeEngineStrings.runsHere }
        view.onSettings = { [weak host] in host?.showChiefSettings() }
    }

    public static func wirePopover(_ popover: HomeChiefSettingsPopover, host: any ChiefComputerHost, conversation: String,
                                   popupChanged: @escaping () -> Void, controlChanged: @escaping () -> Void) {
        let view = popover.content, profile = popover.profile
        wire(profile, host: host, conversation: conversation)
        profile.onTab = popupChanged
        popover.onClose = popupChanged
        profile.computer.pointerPainter = host.chiefComputerPointerPainter { [weak host] in
            host?.chiefDisplayName(conversation) ?? HomeStrings.chiefName
        }
        profile.onExpand = { [weak host, weak popover] in
            popover?.close()
            guard let host else { return }
            let arguments: [String: ActionValue] = ["conversation": .string(conversation), "open": .string("1")]
            _ = host.registry.perform(toggleActionID, invocation: ActionInvocation(arguments: arguments, origin: .user))
        }
        let shown = view.onComputerShown
        view.onComputerShown = {
            shown()
            controlChanged()
        }
    }

    public static func followControl(_ popover: HomeChiefSettingsPopover, popup: HomeChiefComputerPopup?, host: any ChiefComputerHost, conversation: String) {
        let agent = computerKey(host, conversation)
        popover.profile.follow(agent: agent, machine: nil) { [weak host] in host?.chiefComputerControlSource(agent: $0, machine: $1) }
        popup?.followControl(agent: agent, machine: nil) { [weak host] in host?.chiefComputerControlSource(agent: $0, machine: $1) }
    }

    public static func makePopup(host: any ChiefComputerHost, conversation: String, suppressed: @escaping () -> Bool,
                                 open: @escaping () -> Void) -> HomeChiefComputerPopup {
        let popup = HomeChiefComputerPopup()
        popup.section.source = source(host: host, conversation: conversation)
        popup.isSuppressed = suppressed
        popup.onOpen = open
        popup.inUse = { false }
        popup.chief = { [weak host] in host?.chiefDisplayName(conversation) ?? HomeStrings.chiefName }
        popup.section.pointerPainter = host.chiefComputerPointerPainter(chief: popup.chief)
        return popup
    }
}
