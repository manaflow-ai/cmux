import AppKit
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextServer
import Foundation
import LocalAuthentication

/// The read grant card in the app: acpmux keeps the asks and makes the grants (`machine_read_grant.rs`);
/// the app reads them and sends the person's answer over a person-proof acpmux line
/// (`_acpmux/read_grants_get` and `_acpmux/read_grant_answer`, under `read-grants-v1`). acpmux takes an
/// answer only from a connection proven as the person on its local socket.
extension ReadGrantAskServices {
    static let capability = "read-grants-v1"

    static func app(_ services: AppServices) -> ReadGrantAskServices {
        ReadGrantAskServices(
            asks: { [weak services] in
                await withLine(services) { line in
                    guard let asks = (await line.call("_acpmux/read_grants_get", [:]))?["asks"] as? [[String: Any]] else { return nil }
                    return asks.compactMap(ReadGrantAsk.parse)
                } ?? nil
            },
            answer: { [weak services] id, allow in
                await withLine(services) { line in
                    guard line.isPerson else { return false }
                    return await line.call("_acpmux/read_grant_answer", ["id": id, "allow": allow]) != nil
                } ?? false
            },
            confirmOwner: { _ in
                // Touch ID or the login password before every Allow; a Mac that can't ask allows nothing.
                var unavailable: NSError?
                guard LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &unavailable) else { return .unavailable }
                return await LocalDeviceOwnerAuthenticator().authenticate(reason: ReadGrantAskStrings.confirmReason) ? .confirmed : .cancelled
            })
    }

    /// One call on a fresh person line to this app's acpmux, closed after; nil when there is none or it
    /// lacks `read-grants-v1`.
    @MainActor
    private static func withLine<T>(_ services: AppServices?, _ body: (AcpmuxPersonLine) async -> T) async -> T? {
        guard let environment = services.flatMap(QuitAgents.environment),
              case .success(let line) = await AcpmuxPersonLine.connectEnrolling(environment) else { return nil }
        defer { line.close() }
        guard line.capabilities.contains(capability) else { return nil }
        return await body(line)
    }
}

extension ReadGrantAskModel {
    /// The model with its card's panel, made on the first show.
    static func app(_ services: AppServices) -> ReadGrantAskModel {
        let model = ReadGrantAskModel(services: .app(services))
        var panel: ReadGrantAskPanel?
        let person = PersonInputCheck(sources: services.personInput.sources)
        model.present = { [weak model] shown in
            guard let model else { return }
            if shown, panel == nil {
                let made = ReadGrantAskPanel(model: model)
                made.isPersonEvent = { person.isPerson($0) }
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
    /// model (``ReadGrantAskModel/following``).
    func follow() {
        guard let folder = MachineConsentChanges.folder else { return }
        // task-owner: the model's `following`, cancelled with it; one read per folder burst
        following = Task { [weak self] in
            for await _ in await MachineConsentChanges(folder: folder, files: ["read-grants.json"]).events() {
                guard let self, !Task.isCancelled else { return }
                await refresh()
            }
        }
    }
}
