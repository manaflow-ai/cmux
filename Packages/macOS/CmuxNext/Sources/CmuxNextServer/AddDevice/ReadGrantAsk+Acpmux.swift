public import AppKit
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
    /// acpmux takes `scope: "all"` (Allow All Reads) and keeps a project-wide ask.
    public static let scopeCapability = "read-grants-scope-v1"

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
            read: {
                await withLine { line in
                    guard let got = await line.call("_acpmux/read_grants_get", [:]),
                          let asks = got["asks"] as? [[String: Any]] else { return nil }
                    let grants = (got["grants"] as? [[String: Any]] ?? []).compactMap(ReadGrantEntry.parse)
                    return ReadGrantsRead(asks: asks.compactMap(ReadGrantAsk.parse), grants: grants,
                                          allowsAll: line.capabilities.contains(scopeCapability))
                } ?? nil
            },
            answer: { id, allow, scope in
                await withLine { line in
                    guard line.isPerson else { return false }
                    var params: [String: Any] = ["id": id, "allow": allow]
                    // An acpmux before `read-grants-scope-v1` never offered All, and folder is its only answer.
                    if scope == .all {
                        guard line.capabilities.contains(scopeCapability) else { return false }
                        params["scope"] = scope.rawValue
                    }
                    return await line.call("_acpmux/read_grant_answer", params) != nil
                } ?? false
            },
            // Narrows only: acpmux takes it from any local caller that is not a page.
            revoke: { id in
                await withLine { line in await line.call("_acpmux/read_grant_revoke", ["id": id]) != nil } ?? false
            },
            confirmOwner: { _, scope in
                await .deviceOwner(reason: scope == .all ? ReadGrantAskStrings.confirmReasonAll : ReadGrantAskStrings.confirmReason, authenticate)
            })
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
    /// model (``following``). One read first, so an ask already waiting and the grants list show at launch.
    public func follow() {
        guard let folder = MachineConsentChanges.folder else { return }
        // task-owner: the model's `following`, cancelled with it; one read per folder burst
        following = Task { [weak self] in
            await self?.refresh()
            for await _ in await MachineConsentChanges(folder: folder, files: ["read-grants.json"]).events() {
                guard let self, !Task.isCancelled else { return }
                await refresh()
            }
        }
    }
}
