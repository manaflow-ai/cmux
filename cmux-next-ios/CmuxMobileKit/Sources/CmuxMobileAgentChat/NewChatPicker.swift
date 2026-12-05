import CmuxMobileModel
import Foundation

/// The composer's picker of a chat that has not started yet (an agent tab no one sent a message
/// in, or one this phone opened before its Mac made it): the Mac's own choices for the harness the
/// first message starts (``AgentNewChatChoices``), the person's picks over them, and the events
/// that show both in the chat (``AgentSessionEvent/newChatPicker(harness:loading:)``, then the
/// models, modes and effort as a started chat reports them).
///
/// Aziz, 2026-12-04: "I can't see the model / effort / etc picker in the composer bar unless I send
/// a message first", and "make sure all the real picker values are fetched from the Mac
/// beforehand". The values come from the Mac only: the last ones this phone kept for that Mac
/// show at once, the Mac's answer replaces them, and with neither the picker says it loads.
@MainActor
public final class NewChatPicker {
    /// Reads the Mac's choices: `kept`, the last ones this phone kept for that Mac (shown at once),
    /// and `answers`, the Mac's answer when it comes (nil: it lists no such harness, or did not
    /// answer), which ends when nothing more comes.
    public typealias Read = @MainActor () -> (kept: AgentNewChatChoices?, answers: AsyncStream<AgentNewChatChoices?>)

    private let read: Read
    private let fullAccess: @MainActor () -> Bool
    /// The Mac's choices (nil until it answered or a kept copy showed, or when it lists none).
    public private(set) var choices: AgentNewChatChoices?
    /// Nothing kept and the Mac has not answered yet: the picker says it loads.
    public private(set) var loading = false
    /// The person's picks so far.
    public private(set) var picks = AgentChatStart()
    /// The picks as made, in order: replayed on the chat that takes this one's place.
    public private(set) var pickIntents: [AgentClientIntent] = []
    /// The picker's events changed (a pick, the Mac's answer): the chat shows these.
    public var onChange: (@MainActor ([AgentSessionEvent]) -> Void)?
    private var task: Task<Void, Never>?

    /// `fullAccess`: this phone's Full-access setting on the Mac covers it (acpmux `initialize`),
    /// so the Mode menu offers the harness's Full access mode, as a started chat's does.
    public init(read: @escaping Read, fullAccess: @escaping @MainActor () -> Bool = { false }) {
        self.read = read
        self.fullAccess = fullAccess
    }

    isolated deinit {
        task?.cancel()
    }

    /// Reads the Mac's choices, once (the chat's first reader).
    public func start() {
        guard task == nil else { return }
        let (kept, answers) = read()
        choices = kept
        loading = kept == nil
        task = Task { [weak self] in
            for await answer in answers {
                guard let self else { return }
                // A failed read keeps what shows: the kept copy, else nothing.
                if let answer { self.choices = answer }
                self.loading = false
                self.changed()
            }
            guard let self, self.loading else { return }
            self.loading = false
            self.changed()
        }
    }

    /// The start the first message runs with (``AgentNewChatChoices/start(_:)``): nothing of the
    /// phone's when nothing was picked.
    public var chatStart: AgentChatStart { choices?.start(picks) ?? picks }

    /// A pick (`setModel`, `setMode`, `setConfigOption`); false for any other intent, or before the
    /// Mac's choices showed (there is nothing to pick from).
    @discardableResult
    public func pick(_ intent: AgentClientIntent) -> Bool {
        guard let choices else { return false }
        switch intent {
        case .setModel(let id):
            picks.model = id == "default" ? nil : id
        case .setMode(let id):
            picks.mode = id
        case .setConfigOption(let id, let value):
            if id == choices.effortOptionID { picks.effort = value } else { picks.options[id] = value }
        default:
            return false
        }
        pickIntents.append(intent)
        changed()
        return true
    }

    private func changed() {
        onChange?(events)
    }

    /// The picker's state as the chat's events: the harness and whether it loads, then the models,
    /// modes and effort levels the Mac reported, each with the value in force.
    public var events: [AgentSessionEvent] {
        guard let choices else { return [.newChatPicker(harness: nil, loading: loading)] }
        var events: [AgentSessionEvent] = [
            .newChatPicker(harness: choices.harness.id, loading: false),
            // Before the modes: the chat offers Full access by this phone's setting.
            .fullAccess(fullAccess()),
        ]
        let model = choices.model(picks)
        let models = choices.models(picks)
        events.append(.modelsAvailable(models.map { ACPModelInfo(id: $0.id, name: $0.displayName) }, current: model))
        events.append(.modesAvailable(choices.modes.map { ACPMode(id: $0.id, name: $0.name, description: $0.detail) },
                                      current: choices.mode(picks)))
        let efforts = choices.efforts(picks)
        let effort = efforts.isEmpty ? [] : [ACPConfigOption(
            id: choices.effortOptionID, name: choices.harness.effortOption?.name ?? "Effort", category: "thought_level",
            currentValue: choices.effort(picks),
            options: efforts.map { ACPConfigOption.Value(value: $0.id, name: $0.name, description: $0.detail) })]
        events.append(.update(.configOptions(effort)))
        return events
    }
}
