extension AgentPaneCloudMachines {
    /// A team as the page reads it (`team` and each of `teams` of a `cloudMachine.list` reply).
    public struct Team: Equatable, Sendable {
        public var id: String?, backendId: String?
        public var name: String
        public var personal: Bool
        public init(id: String? = nil, backendId: String? = nil, name: String, personal: Bool) {
            (self.id, self.backendId, self.name, self.personal) = (id, backendId, name, personal)
        }

        var reply: [String: Any] { (["name": name, "personal": personal, "id": id, "backendId": backendId] as [String: Any?]).compactMapValues { $0 } }
    }
}
