public import Foundation

extension CloudSetup {
    /// How long a read stands for a start that ``launchReadiness(harness:model:account:readyClaude:reuse:)`` reuses.
    public nonisolated static let readReuse: TimeInterval = 120

    /// ``read`` now; an answer that read anything is kept as ``lastRead``.
    func readNow() async -> Snapshot {
        let snapshot = await read?() ?? .init(personal: nil, organization: nil)
        if snapshot.personal != nil || snapshot.organization != nil { lastRead = (snapshot, now()) }
        return snapshot
    }

    /// Selects the credential used by a Cloud launch and supplies the setup refusal when needed. `reuse`: answer from
    /// ``lastRead`` when it is recent and refuses nothing (``readReuse``), reading again behind it (cmux#73990).
    public func launchReadiness(harness: String?, model: String?, account: String? = nil, readyClaude: Bool = false,
                                reuse: Bool = false) async -> (choice: Choice, refusal: Refusal?) {
        if reuse, let last = lastRead, now().timeIntervalSince(last.at) < Self.readReuse {
            let answer = await launchReadiness(routed(last.snapshot), harness: harness, model: model, account: account, readyClaude: readyClaude)
            if answer.refusal == nil {
                if readBehind == nil { readBehind = Task { [weak self] in _ = await self?.readNow(); self?.readBehind = nil } } // task-owner: one refresh at a time; it ends with its read
                return answer
            }
        }
        return await launchReadiness(routed(await readNow()), harness: harness, model: model, account: account, readyClaude: readyClaude)
    }
}
