import CmuxHomeCore
import CmuxNextActions
import CmuxNextCloud
import CmuxNextHomeEngine
import CmuxNextHostedChief

// The Chief's computer (CmuxNextHostedChief's ChiefComputerWiring and ChiefComputerPages): one-line forwards to the
// App's owners. The machine records, live feed, pointer painter, control source and Open Desktop are in Cloud/AppServices+Cloud.swift.
extension AppServices: ChiefComputerHost {
    func cloudChiefID(_ conversation: String) -> String? { home.cloudChiefs.chief(for: conversation)?.id }
    func chiefDisplayName(_ conversation: String) -> String { home.chiefName(of: ConversationID(conversation)) ?? HomeStrings.chiefName }
    var defaultChiefConversation: String? { home.defaultChiefConversation }
    var cloudPlanID: String? { machines.cloudLimits?.planId }
    var cloudMachinesListed: Bool { machines.cloudLimits != nil }
    var cloudPlanError: String? { machines.cloudLimits == nil ? cloud.planReadError : nil }
    func retryCloudPlan() { Task { await cloud.readPlan() } }
    var cloudMachineRecords: [(id: String, machine: CloudMachine)] { [] }
    func cloudMachineRecord(_ id: String) -> CloudMachine? { nil }
    var computerControl: ChiefComputerControlStore { cloud.computerControl }
    var cloudMachineAPI: CloudDaemon { cloud.machineAPI }
    var chiefBrainRoute: HomeChiefHostedEngine.Send { home.hostedChief.brainRoute }
    func chiefComputerLiveFeed(machine: String, name: String, agentActs: @escaping () -> Bool) -> (any HomeChiefComputerLiveFeed)? { nil }
    func openChiefComputerDesktop(machine: String) {}
    func createCloudMachine(name: String?) async throws -> String { throw CancellationError() }
    func showChiefSettings() { try? settingsWindow.show(section: nil, focus: true, route: "#/settings/chief") }
    func upgradeToPaidPlan() async { await paidPlanUpgrade().start(plan: "pro", source: .cloudRefusal, fallback: nil) }
    func moveDefaultChiefToCloud() { _ = registry.perform(ChiefMoveHandlers.actionID, invocation: ActionInvocation(arguments: ["target": .string(ChiefMoveTargets.cloudID)], origin: .user)) }
}
