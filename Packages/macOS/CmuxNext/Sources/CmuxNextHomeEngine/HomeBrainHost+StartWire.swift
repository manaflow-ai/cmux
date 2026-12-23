/// Wire records for the Chief host start state machine.
extension HomeBrainHost {
    /// `chief_brain.host_start_step`'s state, round-tripped whole.
    nonisolated struct StartState: Codable {
        nonisolated struct Outcome: Codable {
            var kind: String
            var pid: Int32?
        }
        var phase: String?
        var usesAppAcpmux: Bool?
        var hasAcpmux: Bool?
        var pending: String?
        var launchedPid: Int32?
        var outcome: Outcome?
    }

    nonisolated struct StartEvent: Encodable {
        var kind: String
        var usesAppAcpmux: Bool?
        var hasAcpmux: Bool?
        var ok: Bool?
        var stale: Bool?
        var pid: Int32?
        var hasToken: Bool?
    }

    nonisolated struct StartEffect: Decodable {
        var kind: String
        var pid: Int32?
        var seconds: Int?
        var outcome: StartState.Outcome?
    }

    nonisolated struct StartRequest: Encodable {
        var state: StartState
        var event: StartEvent
    }

    nonisolated struct StartReply: Decodable {
        var state: StartState
        var effects: [StartEffect]
    }
}
