import Foundation

/// Moves a batch of started agent chats (for example, the active chats in a workspace or pane)
/// to a single destination machine, waking a paused Cloud V3 target at most once up front.
public nonisolated struct SSHChatBatchMove: Sendable {
    public struct Item: Sendable {
        public var id: String
        public var title: String
        public var chat: CloudMoveTargetRules.Chat

        public init(id: String, title: String, chat: CloudMoveTargetRules.Chat) {
            (self.id, self.title, self.chat) = (id, title, chat)
        }
    }

    public struct MovedItem: Sendable, Equatable {
        public var id: String
        public var title: String
        public var session: String

        public init(id: String, title: String, session: String) {
            (self.id, self.title, self.session) = (id, title, session)
        }
    }

    public struct ConfirmationItem: Sendable, Equatable {
        public var id: String
        public var code: String
        public var dirty: Bool?

        public init(id: String, code: String, dirty: Bool?) {
            (self.id, self.code, self.dirty) = (id, code, dirty)
        }
    }

    public struct FailedItem: Sendable, Equatable {
        public var id: String
        public var message: String

        public init(id: String, message: String) {
            (self.id, self.message) = (id, message)
        }
    }

    public struct Report: Sendable, Equatable {
        public var moved: [MovedItem] = []
        public var needsConfirmation: [ConfirmationItem] = []
        public var failed: [FailedItem] = []
        public var skipped: [String] = []
        public var wakeError: String?

        public var attemptedCount: Int { moved.count + needsConfirmation.count + failed.count }

        public init(moved: [MovedItem] = [], needsConfirmation: [ConfirmationItem] = [],
                    failed: [FailedItem] = [], skipped: [String] = [], wakeError: String? = nil) {
            (self.moved, self.needsConfirmation, self.failed, self.skipped, self.wakeError) =
                (moved, needsConfirmation, failed, skipped, wakeError)
        }
    }

    public typealias Wake = @Sendable () async -> Result<[CloudMoveTargetRules.Peer], SSHMoveRefusal>
    public typealias RunOne = @Sendable (
        _ chat: CloudMoveTargetRules.Chat,
        _ target: String,
        _ peers: [CloudMoveTargetRules.Peer],
        _ options: CloudMoveTargetRules.MoveOptions
    ) async -> CloudMoveTargetRules.MoveResult
    public typealias Progress = @Sendable (_ current: Int, _ total: Int, _ item: Item) async -> Void

    public init() {}

    /// Deduplicates by session id, skips unstarted or Chief chats, optionally wakes a paused Cloud
    /// V3 target once before transferring, and runs each eligible chat move in order.
    public func run(
        items: [Item],
        to target: String,
        peers initialPeers: [CloudMoveTargetRules.Peer],
        options: CloudMoveTargetRules.MoveOptions = .init(),
        wake: Wake? = nil,
        progress: Progress? = nil,
        move: RunOne
    ) async -> Report {
        var report = Report()
        var eligible: [Item] = []
        var seenSessions = Set<String>()

        for item in items {
            guard item.chat.started, !item.chat.chief,
                  let session = item.chat.session, !session.isEmpty,
                  seenSessions.insert(session).inserted else {
                report.skipped.append(item.id)
                continue
            }
            eligible.append(item)
        }

        guard !eligible.isEmpty else { return report }

        var peers = initialPeers
        if let wake {
            switch await wake() {
            case .success(let refreshedPeers):
                peers = refreshedPeers
            case .failure(let error):
                report.wakeError = error.message
                return report
            }
        }

        let total = eligible.count
        for (index, item) in eligible.enumerated() {
            await progress?(index + 1, total, item)
            let outcome = await move(item.chat, target, peers, options)
            switch outcome {
            case .moved(let session):
                report.moved.append(MovedItem(id: item.id, title: item.title, session: session))
            case .needsConfirmation(let code, let dirty):
                report.needsConfirmation.append(ConfirmationItem(id: item.id, code: code, dirty: dirty))
            case .refused(let code):
                report.failed.append(FailedItem(id: item.id, message: code))
            case .failed(let message):
                report.failed.append(FailedItem(id: item.id, message: message))
            }
        }

        return report
    }
}
