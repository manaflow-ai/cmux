import Foundation
import Observation

// New Task's saved drafts: the unsent tasks a person left the composer with. `NewTask.swift` has
// the task itself and the port that starts it.

/// One saved draft as the drafts list shows it: what the composer held, without the bytes of its
/// photos and files, and when it was saved.
public struct NewTaskDraftSummary: Codable, Hashable, Sendable, Identifiable {
    /// A saved file by id and name.
    public struct File: Codable, Hashable, Sendable {
        public var id: String
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public var id: UUID
    public var updatedAt: Date
    public var prompt: String
    public var imageIDs: [String]
    public var files: [File]
    public var picks: [NewTaskPick]
    public var macID: Mac.ID?
    public var directory: String?
    public var name: String
    public var launch: NewTaskLaunch

    public init(_ draft: NewTaskDraft, updatedAt: Date) {
        id = draft.id
        self.updatedAt = updatedAt
        prompt = draft.prompt
        imageIDs = draft.images.map(\.id)
        files = draft.files.map { File(id: $0.id, name: $0.name) }
        picks = draft.picks
        macID = draft.macID
        directory = draft.directory
        name = draft.name
        launch = draft.launch
    }

    /// The row's first line: the prompt's first line, else the name, else "No prompt yet".
    public var title: String {
        let line = prompt.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first
            .map(String.init) ?? ""
        if !line.isEmpty { return line }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? "No prompt yet" : typed
    }

    public var hasPrompt: Bool { !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The same content, whenever it was saved: a resumed draft left as it was is not changed.
    public func sameContent(as other: NewTaskDraftSummary) -> Bool {
        var a = self, b = other
        a.updatedAt = .distantPast
        b.updatedAt = .distantPast
        return a == b
    }
}

/// The saved drafts of one account on this phone.
@MainActor
public protocol NewTaskDrafts: AnyObject, Observable {
    /// How many drafts are saved.
    var count: Int { get }
    /// Whether the first read finished. The drafts sheet never says "none" before it has.
    var isLoaded: Bool { get }
    /// Reads the saved drafts once. Safe to call again.
    func load() async
    /// A saved draft's row, when the newest ones in memory include it.
    func summary(_ id: UUID) -> NewTaskDraftSummary?
    /// Saves `draft`, over the one with its id. An empty draft is not kept.
    func save(_ draft: NewTaskDraft)
    func delete(_ ids: Set<UUID>)
    /// The whole draft, photos and files included; nil when it is gone.
    func draft(_ id: UUID) async -> NewTaskDraft?
    /// The saved drafts newest first, without `id` (the one the composer holds), paged and live.
    func list(excluding id: UUID?) -> any PagedRepository<NewTaskDraftSummary>
}
