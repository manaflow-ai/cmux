extension AgentPaneCloudMachines {
    /// A team as the page reads it (`team` and each of `teams` of a `cloudMachine.list` reply).
    public nonisolated struct Team: Equatable, Sendable {
        public var id: String?
        public var name: String
        public var personal: Bool
        public init(id: String? = nil, name: String, personal: Bool) {
            (self.id, self.name, self.personal) = (id, name, personal)
        }

        var reply: [String: Any] {
            var value: [String: Any] = ["name": name, "personal": personal]
            if let id { value["id"] = id }
            return value
        }
    }
}
