public import CmuxNextDaemon

nonisolated extension RemoteLayerPanes {
    /// Where each of `tabs` is, by this Mac's terminal daemon (`closed.lookup`); nil when it does not answer: it is
    /// starting, gone, or older. `link`: the app's connection to it.
    public static func findTabs(link: CloudAPIDaemonLink) -> @Sendable ([String]) async -> [String: String]? {
        { tabs in
            guard let connection = link.connection,
                  case .array(let found)? = try? await ResourceRelayClient(connection: connection)
                      .send(operation: "closed.lookup", params: ["tabs": .array(tabs.map(JSONValue.string))], idempotencyKey: nil)
            else { return nil }
            return found.reduce(into: [:]) { statuses, row in
                guard case .object(let row) = row, case .string(let tab)? = row["tab"],
                      case .string(let status)? = row["status"] else { return }
                statuses[tab] = status
            }
        }
    }
}
