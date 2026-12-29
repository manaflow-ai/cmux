public import CmuxNextDaemon
public import Foundation

extension NewTabChoiceMemory: NewTabChoiceMemoryReading {}
nonisolated extension AgentPaneStateLoss: PairedQuitRecordChecking {}
nonisolated extension AcpmuxCheckedLine: AcpmuxLineConnecting {}

nonisolated extension AcpmuxEnvironment: AcpmuxLineEnvironment {
    public func makeCheckedLine() -> any AcpmuxLineConnecting {
        AcpmuxCheckedLine(environment: self)
    }
}

public nonisolated extension AgentPaneHostProviding {
    func localAcpmuxConnection() async -> (url: URL, token: String)? {
        guard let connection = try? await handshake(sessionId: nil).connection,
              connection.remote == nil else { return nil }
        return (connection.url, connection.dashboardToken)
    }
}
