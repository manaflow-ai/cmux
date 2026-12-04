import CmuxNextActions
import CmuxNextHostedChief
import CmuxNextSettings
import Foundation

// `cmux cloud computer-control` and `cmux cloud chief-computer` for Hosted Chief.
extension CloudHandlers {
    static func bindComputerControl(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services, store = services.cloud.computerControl
        store.onHumanRequested = { [weak services] machine, state in services.map { postComputerAsk($0, machine: machine, reason: state.reason) } }
        store.onAskEnded = { [weak services] machine in services?.notifications.desktop.withdraw(["chief-computer." + machine]) }
        _ = registry.bindEffect("cloud.computerControl", requires: nil) { invocation in
            store.effect(invocation, knows: { _ in false })
        }
        // `cmux cloud chief-computer`: a Chief of this Mac drives its own computer (ChiefComputerControlClient+Act.swift). Cloud Chiefs and Chief computers are out of scope for now (local chiefs only); revisit later.
        // _ = registry.bindEffect("cloud.chiefComputer", requires: nil) { ChiefComputerControlClient(send: services.home.hostedChief.brainRoute).actEffect($0) }
    }

    private static func postComputerAsk(_ services: AppServices, machine: String, reason: String?) {
        let center = services.notifications
        var arrival = NotificationPolicy.Arrival(source: .agent)
        arrival.appActive = services.appActiveSource()
        arrival.soundEvent = .message
        let components = Calendar.current.dateComponents([.hour, .minute], from: Date())
        arrival.minuteOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        var decision = NotificationPolicy(prefs: center.preferences).decide(arrival)
        guard !decision.acknowledge, center.desktopPostingEnabled else { return }
        center.soundGate.admit(&decision, cooldownSeconds: center.preferences.sounds.cooldownSeconds)
        let text = ChiefComputerControlStore.askText(machine: machine, reason: reason)
        if decision.desktop {
            center.desktop.post(id: "chief-computer." + machine, title: text.title, body: text.body, surface: nil, workspace: nil, defaultSound: decision.sound == "default")
        }
        if let sound = decision.sound, !decision.desktop || sound != "default" { center.soundGate.player.play(sound, volume: decision.soundVolume, banner: decision.desktop) }
        if let mode = decision.bounce { center.dockAttention.bounce(untilActive: mode == .untilActive) }
    }
}
