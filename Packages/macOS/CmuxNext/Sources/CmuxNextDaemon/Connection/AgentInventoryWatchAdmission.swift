/// A completed admission: the owner watch's receipt on the captured transport.
///
/// The admission receipt variant (`agent-inventory-watch-admission-v1`, with an absence proof on a
/// temporary refusal) is gone: the agent session daemon that served it is not part of cmux-tui any more.
enum AgentInventoryWatchAdmission: Sendable {
    case accepted(AgentInventoryWatchReceipt)

    static func perform(transport: LineTransport, machine: ResourceID) async throws -> Self {
        let receipt = try await DaemonConnection.perform(MachineAgentInventoryWatchRequest(expectedMachineID: machine),
                                                         on: transport, timeout: .seconds(15))
        guard receipt.machine == machine else { throw DaemonError.malformedResponse("Inventory watch receipt owner mismatch") }
        return .accepted(receipt)
    }
}
