public import CmuxNextAgentPane
public import CmuxNextServer

/// The read grant card's line is the app's person-proof acpmux line (``ReadGrantAskLine``).
extension AcpmuxPersonLine: ReadGrantAskLine {}

extension ReadGrantAskModel {
    static func app(_ services: AppServices) -> ReadGrantAskModel {
        .withPanel(.acpmux(open: { [weak services] in
            guard let environment = services.flatMap(QuitAgents.environment) else { return nil }
            return try? await AcpmuxPersonLine.connectEnrolling(environment).get()
        }, authenticate: { await LocalDeviceOwnerAuthenticator().authenticate(reason: $0) }),
        isPersonEvent: { [person = PersonInputCheck(sources: services.personInput.sources)] in person.isPerson($0) })
    }
}
