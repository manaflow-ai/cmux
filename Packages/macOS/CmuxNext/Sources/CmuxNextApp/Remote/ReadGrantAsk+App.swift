public import CmuxNextAgentPane
public import CmuxNextServer

extension AcpmuxPersonLine: ReadGrantAskLine {}
extension AcpmuxPersonLease: ReadGrantAskLine {}

extension ReadGrantAskModel {
    static func app(_ services: AppServices) -> ReadGrantAskModel {
        let person = PersonInputCheck(sources: services.personInput.sources), session = AcpmuxPersonSession()
        return .withPanel(.acpmux(open: { [weak services] in
            guard let environment = services.flatMap(QuitAgents.environment),
                  case .success(let line) = await session.connectEnrolling(environment) else { return nil }
            return line
        }, authenticate: { await LocalDeviceOwnerAuthenticator().authenticate(reason: $0) }), isPersonEvent: { person.isPerson($0) })
    }
}
