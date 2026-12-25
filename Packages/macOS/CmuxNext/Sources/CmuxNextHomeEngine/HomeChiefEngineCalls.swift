import CmuxNextDaemon

/// `chief.automation.list|update` on the daemon in front of a brain, for the local and the
/// paired-server brain alike.
nonisolated enum HomeChiefAutomationCalls {
    static func list(on connection: DaemonConnection?, chief: String?) async throws(HomeChiefEngineError) -> [ChiefAutomation] {
        guard let connection else { throw .unreachable }
        do {
            return try await ChiefControlClient(connection).chiefAutomations(chief: chief)
        } catch {
            throw HomeChiefEngineError(error)
        }
    }

    static func update(_ id: String, _ action: ChiefAutomationAction, on connection: DaemonConnection?,
                       chief: String?) async throws(HomeChiefEngineError) -> [ChiefAutomation] {
        guard let connection else { throw .unreachable }
        do {
            return try await ChiefControlClient(connection).updateChiefAutomation(id, action, chief: chief)
        } catch {
            throw HomeChiefEngineError(error)
        }
    }
}

/// One `chief.engine.set` of the given fields (nil, sent as "default", clears
/// one; a field not given is left as it is), for the local and the
/// paired-server brain alike.
nonisolated enum HomeChiefEngineSet {
    /// The fields a set sends: the conversation, memory, classifier and computer fields.
    static var fieldKeys: Set<String> { ChiefControlClient.engineSetKeys }

    @discardableResult
    static func send(_ fields: [String: String?],
                     on connection: DaemonConnection, chief: String? = nil) async throws(HomeChiefEngineError) -> ChiefEngineReport {
        let sent = fields.filter { fieldKeys.contains($0.key) }.mapValues { $0 ?? "default" }
        do {
            return try await ChiefControlClient(connection).setChiefEngine(sent, chief: chief)
        } catch let error as ChiefControlError {
            throw HomeChiefEngineError(error)
        } catch {
            throw .other(String(describing: error))
        }
    }
}
