import Foundation
import Observation

/// The creation chat: the person describes a widget, an agent writes its script, the app
/// checks it at every size and shows it; follow-ups edit it. Nothing is saved until the
/// person taps Add (or Save, when editing).
@MainActor
@Observable
public final class WidgetStudioModel {
    public enum Line: Identifiable, Hashable {
        case person(id: UUID, text: String)
        case agent(id: UUID, name: String, text: String)
        case failure(id: UUID, text: String)

        public var id: UUID {
            switch self {
            case .person(let id, _), .agent(let id, _, _), .failure(let id, _): id
            }
        }
    }

    public private(set) var lines: [Line] = []
    /// The chat shows its newest lines; a widget conversation is a few turns.
    public static let shownLines = 60
    public var draft: AgentWidgetSpec?
    public private(set) var isWriting = false
    public var family: AgentWidgetFamily = .small
    /// Whether the draft is a saved widget being edited.
    public let isEditing: Bool

    let host: AgentWidgetsHost
    private var task: Task<Void, Never>?

    public init(host: AgentWidgetsHost = .shared, editing spec: AgentWidgetSpec? = nil) {
        self.host = host
        self.draft = spec
        self.isEditing = spec.map { host.store.spec(id: $0.id) != nil } ?? false
        if let spec, !isEditing {
            lines = [.agent(id: UUID(), name: host.author?.name ?? "cmux", text: String(localized: "Here's “\(spec.name)”. Tell me what to change, or add it as it is.", bundle: .module))]
        }
    }

    public var snapshot: CmuxWidgetSnapshot { host.snapshot() }

    public var canSend: Bool { !isWriting }

    public var authorName: String { host.author?.name ?? "cmux" }

    public var unavailableReason: String? {
        host.author == nil ? host.authorUnavailableReason : nil
    }

    public func send(_ text: String) {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !isWriting else { return }
        lines.append(.person(id: UUID(), text: request))
        guard let author = host.author else {
            lines.append(.failure(id: UUID(), text: host.authorUnavailableReason))
            return
        }
        isWriting = true
        let current = draft
        let snapshot = snapshot
        task = Task { [weak self] in
            let outcome = await Self.write(request: request, current: current, author: author, snapshot: snapshot)
            guard let self else { return }
            self.isWriting = false
            switch outcome {
            case .success(let (spec, note)):
                self.draft = spec
                self.lines.append(.agent(id: UUID(), name: author.name, text: note))
            case .failure(let message):
                self.lines.append(.failure(id: UUID(), text: message.text))
            }
        }
    }

    public func cancel() {
        task?.cancel()
        isWriting = false
    }

    struct Failure: Error { var text: String }

    /// Asks the agent, extracts the script, runs it at every size; one retry with the error.
    nonisolated static func write(request: String, current: AgentWidgetSpec?, author: any WidgetAuthor, snapshot: CmuxWidgetSnapshot) async -> Result<(AgentWidgetSpec, String), Failure> {
        var lastError: String?
        for _ in 0..<2 {
            let prompt = WidgetAuthoringGuide.prompt(request: request, current: current, error: lastError)
            let reply: String
            do {
                reply = try await author.reply(to: prompt)
            } catch {
                return .failure(Failure(text: error.localizedDescription))
            }
            if Task.isCancelled { return .failure(Failure(text: String(localized: "Stopped.", bundle: .module))) }
            guard let extracted = WidgetAuthoringGuide.extract(from: reply) else {
                lastError = "Your reply had no ```js block defining render(ctx)."
                continue
            }
            var spec = current ?? AgentWidgetSpec(name: extracted.title ?? String(request.prefix(32)), prompt: request, source: extracted.source)
            spec.source = extracted.source
            spec.updatedAt = Date()
            spec.disabledReason = nil
            if current == nil {
                spec.prompt = request
                spec.symbol = symbol(for: request + " " + extracted.source)
            }
            if let title = extracted.title, current == nil { spec.name = title }
            if let error = WidgetAuthoringGuide.validate(spec, snapshot: snapshot) {
                lastError = error.localizedDescription
                continue
            }
            let note = notes(in: reply, dropping: extracted.title) ?? String(localized: "Done. Check each size above, then add it.", bundle: .module)
            return .success((spec, note))
        }
        return .failure(Failure(text: String(localized: "The agent's widget didn't run: \(lastError ?? "unknown error")", bundle: .module)))
    }

    /// The reply's prose outside the code block, short.
    nonisolated static func notes(in reply: String, dropping title: String? = nil) -> String? {
        var out: [String] = []
        var inFence = false
        var droppedTitle = title == nil
        for line in reply.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inFence.toggle(); continue }
            if !droppedTitle, let title, line.contains(title) { droppedTitle = true; continue }
            if !inFence { out.append(line) }
        }
        let text = out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(280))
    }

    nonisolated static func symbol(for text: String) -> String {
        let lower = text.lowercased()
        let table: [(String, String)] = [
            ("score", "trophy"), ("pr ", "arrow.triangle.pull"), ("pull", "arrow.triangle.pull"),
            ("notif", "bell.badge"), ("waiting", "bell.badge"), ("agent", "sparkles"),
            ("weather", "cloud.sun"), ("brief", "text.quote"), ("ask", "text.quote"), ("time", "timer"),
        ]
        return table.first { lower.contains($0.0) }?.1 ?? "square.grid.2x2"
    }

    /// A control tapped in the preview: runs the script's action on the draft's state.
    public func perform(action: String, value: String?) {
        guard let draft else { return }
        if case .success(let state) = WidgetRuntime.perform(action: action, value: value, spec: draft, snapshot: snapshot, context: WidgetRenderContext(family: family)) {
            self.draft?.state = state
        }
    }

    /// Saves the draft and redraws the widgets. Returns the saved widget.
    @discardableResult
    public func save() -> AgentWidgetSpec? {
        guard var draft else { return nil }
        if let name = draft.name.nilIfBlank { draft.name = name } else { draft.name = String(localized: "My widget", bundle: .module) }
        draft.updatedAt = Date()
        host.save(draft)
        host.answerPendingAsks()
        return draft
    }
}

extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
