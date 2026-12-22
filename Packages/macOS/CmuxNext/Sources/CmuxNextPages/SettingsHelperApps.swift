public import CmuxNextSettings
import Foundation

/// Settings > Extensions > Helper Apps: the helpers a person can open in a pane, the sample helper this build
/// carries first, then each one they added (CmuxNextRemoteLayerPane's `RemoteLayerPanes.openable`), with Open and Remove.
/// `cmux.settings.helpers.list` answers `{available, helpers}`; `cmux.settings.helpers.run {action, id}` opens one in a
/// new tab of the focused pane or removes an added one, and answers `{error?}`. The page only forwards: Open is
/// `remoteLayer.open {helper}`, the same admission as a path, and Remove is `remoteLayer.helpers.remove`, which keeps
/// what the helper saved in cmux unless the person chose to delete it (`data: "delete"`). Only the Settings page
/// itself may run them, on the person's click.
@MainActor
public final class SettingsHelperApps: PageProvider {
    public static let listOp = "cmux.settings.helpers.list"
    public static let runOp = "cmux.settings.helpers.run"
    /// The id the sample helper is listed by (`RemoteLayerPanes.sampleID`).
    public static let sampleID = "cmux.sample"
    public enum Action: String, Sendable { case open, remove }

    /// One control request's answer: its reply, or its refusal's text.
    public enum Reply: Equatable, Sendable { case value(JSONValue), refused(String) }

    /// The control methods the card forwards to: the App's router, or a test's.
    public struct Host {
        /// One control request's answer; nil when there is no router yet.
        public var call: @MainActor (String, [String: JSONValue]) async -> Reply?

        public init(call: @escaping @MainActor (String, [String: JSONValue]) async -> Reply?) {
            self.call = call
        }
    }

    private let host: Host
    private let personOnly: String

    public init(host: Host, personOnly: String) {
        (self.host, self.personOnly) = (host, personOnly)
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.listOp:
            guard case .value(let reply)? = await host.call("remoteLayer.helpers.openable", [:]) else { return ["available": false] }
            return ["available": true, "helpers": reply["helpers"] ?? .array([])]
        case Self.runOp:
            // A person's click on a row's button in Settings, never a script (another page's, or one in Settings).
            guard context.page == PageDescriptor.settings.id, context.userGesture || context.isConfirmedUser else {
                throw PageError(code: PageNativeOp.userOnlyCode, message: personOnly)
            }
            guard let action = params["action"]?.stringValue.flatMap(Action.init(rawValue:)),
                  let id = params["id"]?.stringValue, !id.isEmpty else {
                throw PageError.invalidParams("action (open or remove) and id are required")
            }
            // The sample is part of cmux: nothing to remove.
            if action == .remove, id == Self.sampleID { throw PageError.invalidParams("the sample helper comes with cmux") }
            let method = action == .open ? "remoteLayer.open" : "remoteLayer.helpers.remove"
            var call: [String: JSONValue] = ["helper": .string(id)]
            // Said only here, after the check above that this is the person's click: no program deletes their data.
            if action == .remove, params["data"]?.stringValue == "delete" { (call["data"], call["origin"]) = ("delete", "user") }
            switch await host.call(method, call) {
            case .value(let reply)?: return reply["error"].map { ["error": $0] } ?? .object([:])
            case .refused(let message)?: return ["error": .string(message)]
            case nil: throw PageError.invalidParams("cmux has no control router yet")
            }
        default:
            throw PageError.unknownOp(op)
        }
    }
}
