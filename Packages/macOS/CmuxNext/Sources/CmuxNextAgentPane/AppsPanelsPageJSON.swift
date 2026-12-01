import CmuxNextApps
import CmuxNextSettings
import Foundation

// The page speaks JSONValue, the apps client AppJSON: the same JSON, converted at this edge.

func panelJSON(_ panel: AppSessionInfoPanel) -> JSONValue {
    var value: [String: JSONValue] = ["app": .string(panel.app), "section": .string(panel.section), "title": .string(panel.title)]
    if let symbol = panel.symbol { value["symbol"] = .string(symbol) }
    if let maxRows = panel.maxRows { value["maxRows"] = .number(Double(maxRows)) }
    return .object(value)
}

/// `{mount_id, revision, ops, reset?}`: one ops batch, `revision` the mount's scene revision it makes.
func sceneJSON(mountID: String, revision: Int, ops: [AppSceneOp], reset: Bool) -> JSONValue {
    var value: [String: JSONValue] = ["mount_id": .string(mountID), "revision": .number(Double(revision)),
                                      "ops": .array(ops.map { pageJSON($0.json) })]
    if reset { value["reset"] = .bool(true) }
    return .object(value)
}

/// `{mount_id, status, reason?}`: the host model's status, the failure's raw reason or the disconnected line.
func statusJSON(mountID: String, status: AppSceneModel.Status) -> JSONValue {
    var value: [String: JSONValue] = ["mount_id": .string(mountID)]
    switch status {
    case .loading: value["status"] = .string("loading")
    case .ready: value["status"] = .string("ready")
    case let .failed(reason):
        value["status"] = .string("failed")
        value["reason"] = .string(reason)
    case let .disconnected(reason):
        value["status"] = .string("disconnected")
        value["reason"] = .string(reason)
    }
    return .object(value)
}

/// `{mount_id, reload_failure: {reason}|null}`: the kept view's refused save, or none.
func reloadFailureJSON(mountID: String, reason: String?) -> JSONValue {
    .object(["mount_id": .string(mountID), "reload_failure": reason.map { .object(["reason": .string($0)]) } ?? .null])
}

/// What ``AppsPanelsPageProvider`` follows of a mount's model.
struct MountState: Equatable, Sendable {
    let status: AppSceneModel.Status
    let reloadFailure: String?
}

func pageJSON(_ value: AppJSON) -> JSONValue {
    switch value {
    case .null: .null
    case let .bool(value): .bool(value)
    case let .number(value): .number(value)
    case let .string(value): .string(value)
    case let .array(values): .array(values.map(pageJSON))
    case let .object(values): .object(values.mapValues(pageJSON))
    }
}

func appJSON(_ value: JSONValue) -> AppJSON {
    switch value {
    case .null: .null
    case let .bool(value): .bool(value)
    case let .number(value): .number(value)
    case let .string(value): .string(value)
    case let .array(values): .array(values.map(appJSON))
    case let .object(values): .object(values.mapValues(appJSON))
    }
}
