public import CmuxNextHostedChief

extension HomeCloudChiefs {
    /// The cloud Chief whose main conversation is `conversation`: its agent id and whether a
    /// paired server runs it, from the Chief tab's Chiefs, else from `records` (the directory's
    /// `chief.list`); nil while neither knows it.
    public func placement(of conversation: String, records: [HomeChiefRecord]) -> (id: String, placed: Bool)? {
        placement(of: conversation, records: records.map { ($0.id, $0.mainConversation, $0.placed) })
    }
}
