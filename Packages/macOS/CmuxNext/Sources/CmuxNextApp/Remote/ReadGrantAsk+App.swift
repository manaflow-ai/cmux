public import CmuxNextAgentPane
public import CmuxNextServer

/// The read grant card's line is the app's person-proof acpmux line (``ReadGrantAskLine``).
extension AcpmuxPersonLine: ReadGrantAskLine {}

extension ReadGrantAskModel {
    static func app(_ services: AppServices) -> ReadGrantAskModel {
        let person = PersonInputCheck(sources: services.personInput.sources)
        return .withPanel(.acpmux(open: { [weak services] in
            guard let environment = services.flatMap(QuitAgents.environment),
                  case .success(let line) = await AcpmuxPersonLine.connectEnrolling(environment) else { return nil }
            return line
        }, authenticate: { await LocalDeviceOwnerAuthenticator().authenticate(reason: $0) }), isPersonEvent: { person.isPerson($0) })
    }
}
