public import AppKit
import CmuxNextCompat
import LocalAuthentication

/// A person-proof line to this Mac's acpmux (the app's `AcpmuxPersonLine`), for the read grant card:
/// acpmux keeps the asks and makes the grants (`machine_read_grant.rs`); the card reads them and sends the
/// person's answer (`_acpmux/read_grants_get` and `_acpmux/read_grant_answer`, under `read-grants-v1`).
/// acpmux takes an answer only from a connection proven as the person on its local socket.
@MainActor
public protocol ReadGrantAskLine: AnyObject {
    /// acpmux took the person proof: this connection may answer.
    var isPerson: Bool { get }
    /// The surfaces this acpmux serves.
    var capabilities: Set<String> { get }
    func call(_ method: String, _ params: [String: Any]) async -> [String: Any]?
    func close()
}

extension JoinConsentConfirm {
    /// Touch ID or the login password through `authenticate`; a Mac that can't ask confirms nothing.
    @MainActor
    public static func deviceOwner(reason: String, _ authenticate: @MainActor (String) async -> Bool) async -> JoinConsentConfirm {
        var unavailable: NSError?
        guard LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &unavailable) else { return .unavailable }
        return await authenticate(reason) ? .confirmed : .cancelled
    }
}

extension ReadGrantAskServices {
    public static let capability = "read-grants-v1"

    /// The card's calls, each on a fresh line from `open` (nil when there is no acpmux), closed after.
    /// `authenticate` is the device owner check before every Allow.
    public static func acpmux(open: @escaping @MainActor () async -> (any ReadGrantAskLine)?,
                              authenticate: @escaping @MainActor (String) async -> Bool) -> ReadGrantAskServices {
        @MainActor func withLine<T>(_ body: (any ReadGrantAskLine) async -> T) async -> T? {
            guard let line = await open() else { return nil }
            defer { line.close() }
            guard line.capabilities.contains(capability) else { return nil }
            return await body(line)
        }
        return ReadGrantAskServices(
            asks: {
                await withLine { line in
                    guard let asks = (await line.call("_acpmux/read_grants_get", [:]))?["asks"] as? [[String: Any]] else { return nil }
                    return asks.compactMap(ReadGrantAsk.parse)
                } ?? nil
            },
            answer: { id, allow in
                await withLine { line in
                    guard line.isPerson else { return false }
                    return await line.call("_acpmux/read_grant_answer", ["id": id, "allow": allow]) != nil
                } ?? false
            },
            confirmOwner: { ask in await .deviceOwner(reason: ReadGrantAskStrings.confirm(ask), authenticate) })
    }
}

extension ReadGrantAskModel {
    /// The model with its card's panel, made on the first show; `isPersonEvent` tells the person's own click.
    public static func withPanel(_ services: ReadGrantAskServices, isPersonEvent: @escaping @MainActor (NSEvent) -> Bool) -> ReadGrantAskModel {
        let model = ReadGrantAskModel(services: services)
        var panel: ReadGrantAskPanel?
        model.present = { [weak model] shown in
            guard let model else { return }
            if shown, panel == nil {
                let made = ReadGrantAskPanel(model: model)
                made.isPersonEvent = isPersonEvent
                panel = made
            }
            panel?.setShown(shown)
        }
        model.redraw = { [weak model] in
            guard let model, model.ask != nil else { return }
            panel?.setShown(true)
        }
        return model
    }

    /// Follows acpmux's consent folder, where an ask lands (`read-grants.json`): each burst of changes
    /// there is one `read_grants_get`, never a read of the file. Event-driven, never a poll; ends with the
    /// model (``following``).
    public func follow() {
        guard let folder = MachineConsentChanges.folder else { return }
        let file = folder.appending(path: "read-grants.json", directoryHint: .notDirectory)
        follow({ await MachineConsentChanges(folder: folder, files: [file.lastPathComponent]).events() },
               waits: { await Self.written(file) })
    }

    @concurrent private nonisolated static func written(_ file: URL) async -> Bool { FileManager.checked.fileExists(atPath: file.path) }

    /// ``follow()`` over `changes`; `waits`: whether acpmux wrote anything a card could show.
    func follow(_ changes: @escaping @Sendable () async -> AsyncStream<Void>, waits: @escaping @Sendable () async -> Bool) {
        // task-owner: the model's `following`, cancelled with it; one read per folder burst
        following = Task { [weak self] in
            for await _ in await changes() {
                guard let self, !Task.isCancelled else { return }
                await refresh()
            }
        }
    }
}
