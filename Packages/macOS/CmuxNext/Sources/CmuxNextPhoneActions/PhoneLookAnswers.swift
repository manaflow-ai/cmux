public import CmuxNextActions
public import CmuxNextPhone
import CmuxNextCompat
public import Foundation

/// What `phone.ui` and `phone.screenshot` answer agents (the `ip_*` tools): element ids an action can target, and
/// the screenshot's points-per-pixel scale.
@MainActor
public struct PhoneLookAnswers {
    public init() {}
    /// `phone.ui`: the front app's tree, each element with its `id` (`e<N>`, its place in the depth-first list),
    /// which `element` on tap, double tap and long press accepts (``PhoneElementLookup``).
    public static func tree(_ invocation: ActionInvocation, _ phones: PhoneService) async throws -> [String: ActionResultValue] {
        let device = try await PhoneActionArgs.device(invocation, phones)
        let tree = try await phones.accessibilityTree(device.id)
        return ["device": .string(device.id.description), "elements": .int(tree.flattened.count),
                "tree": .string(try treeJSON(tree))]
    }

    /// `phone.list`: every phone this Mac sees, read again, with what each can do, and the tools missing to see more.
    public static func list(_ phones: PhoneService) async throws -> [String: ActionResultValue] {
        let listed = try await phones.reload()
        let rows = listed.map { device in
            ListRow(id: device.id.description, name: device.name, model: device.model, os: device.osVersion,
                    ready: device.state.isReady, capabilities: phones.capabilities(device).names)
        }
        var result: [String: ActionResultValue] = ["count": .int(listed.count), "devices": .string(try await listJSON(rows))]
        let missing = await phones.missingTools.map(\.rawValue).sorted()
        if !missing.isEmpty { result["missing"] = .string(missing.joined(separator: ",")) }
        return result
    }

    /// One phone of `phone.list`'s `devices`.
    nonisolated struct ListRow: Sendable {
        let id, name, model, os: String
        let ready: Bool
        let capabilities: [String]
    }

    /// `phone.list`'s `devices` as a JSON array, keys sorted, coded off the main actor.
    @concurrent nonisolated static func listJSON(_ rows: [ListRow]) async throws -> String {
        let objects = rows.map { row -> [String: Any] in
            ["id": row.id, "name": row.name, "model": row.model, "os": row.os, "ready": row.ready,
             "capabilities": row.capabilities]
        }
        let data = try JSONSerialization.data(withJSONObject: objects, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// The tree as JSON with ids in depth-first order, keys sorted.
    nonisolated static func treeJSON(_ tree: PhoneElement) throws -> String {
        var next = 0
        func node(_ element: PhoneElement) -> [String: Any] {
            var fields: [String: Any] = ["id": "e\(next)", "role": element.role, "label": element.label,
                                         "identifier": element.identifier, "value": element.value,
                                         "frame": ["x": element.frame.x, "y": element.frame.y,
                                                   "width": element.frame.width, "height": element.frame.height]]
            next += 1
            fields["children"] = element.children.map(node)
            return fields
        }
        let data = try JSONSerialization.data(withJSONObject: node(tree), options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// `phone.screenshot`'s answer: the saved file, the phone, and the pixels per point when known (``scale``).
    public static func screenshot(_ file: URL, _ device: PhoneDevice, _ phones: PhoneService) async -> [String: ActionResultValue] {
        var result: [String: ActionResultValue] = ["path": .string(file.path), "device": .string(device.id.description)]
        if let scale = await scale(file, device, phones) { result["scale"] = .double(scale) }
        return result
    }

    /// The screenshot at `file`'s pixels per point (2 or 3 on iPhones), nil when either size is unknown.
    public static func scale(_ file: URL, _ device: PhoneDevice, _ phones: PhoneService) async -> Double? {
        guard let points = try? await phones.backend.screenPoints(device.id), points.x > 0,
              let pixels = await pngWidth(file) else { return nil }
        let scale = (Double(pixels) / min(points.x, points.y)).rounded()
        return scale >= 1 ? scale : nil
    }

    /// The short side of the PNG at `file`, read from its header off the main thread.
    @concurrent nonisolated static func pngWidth(_ file: URL) async -> Int? {
        guard let data = try? Data(blockingContentsOf: file), data.count >= 24, data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return nil }
        func int(_ at: Int) -> Int { data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        return min(int(16), int(20))
    }
}
