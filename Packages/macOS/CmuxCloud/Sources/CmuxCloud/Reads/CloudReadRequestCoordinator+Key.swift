import Foundation

extension CloudReadRequestCoordinator {
    public struct Key: Hashable, Sendable {
        public init(
            path: String,
            accountID: String? = nil,
            generation: UInt64? = nil,
            teamID: String? = nil,
            backendRoute: String? = nil
        ) {
            self.path = path
            self.accountID = accountID
            self.generation = generation
            self.teamID = teamID
            self.backendRoute = backendRoute
        }

        public let path: String
        public let accountID: String?
        public let generation: UInt64?
        public let teamID: String?
        public let backendRoute: String?
    }
}
