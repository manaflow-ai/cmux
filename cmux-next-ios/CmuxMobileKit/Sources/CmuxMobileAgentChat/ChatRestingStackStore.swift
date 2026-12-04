import Foundation

/// Where `AgentChatSurface.lastRestingStack` lives: in memory for every read, and in defaults so that a relaunch has it
/// too. Each transcript placed in a workspace tab sets the value on every update. Two tabs rest with different stacks
/// (a streaming tab with its status row is 100 pt, an idle one is 48 pt), so the value alternates for as long as an
/// answer streams. Writing defaults on each of those sets cost 7% of the main thread while a chat streamed (2026-12-04
/// hang tour). Each write was a cfprefsd call, and its change notification made every defaults observer read again on
/// the main thread. Defaults now get the latest value once the value has stopped changing for `saveDelay`, and only when
/// it differs from what they hold.
@MainActor
final class ChatRestingStackStore {
    static let shared = ChatRestingStackStore(defaults: .standard)

    static let key = "cmux.chat.restingStack.v1"

    private let defaults: UserDefaults
    private let saveDelay: Duration
    private var loaded = false
    private var current: ChatRestingStack?
    /// What defaults hold, once read or written.
    private var saved: ChatRestingStack?
    private var pendingSave: Task<Void, Never>?

    init(defaults: UserDefaults, saveDelay: Duration = .seconds(1)) {
        self.defaults = defaults
        self.saveDelay = saveDelay
    }

    var value: ChatRestingStack? {
        get {
            loadIfNeeded()
            return current
        }
        set {
            loadIfNeeded()
            guard newValue != current else { return }
            current = newValue
            scheduleSave()
        }
    }

    /// Whether a change is waiting to be written.
    var hasPendingSave: Bool { pendingSave != nil }

    /// Writes the latest value now, if defaults hold another one.
    func save() {
        pendingSave?.cancel()
        pendingSave = nil
        guard current != saved else { return }
        saved = current
        defaults.set(current.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key)
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        current = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(ChatRestingStack.self, from: $0) }
        saved = current
    }

    /// The write waits until the value has been still for `saveDelay`. A value that alternates on every update never
    /// reaches defaults until it settles. A value that changes and then changes back writes nothing.
    private func scheduleSave() {
        pendingSave?.cancel()
        guard current != saved else {
            pendingSave = nil
            return
        }
        let delay = saveDelay
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }
}
