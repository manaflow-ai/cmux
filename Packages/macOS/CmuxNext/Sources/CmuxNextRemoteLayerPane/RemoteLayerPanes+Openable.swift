import CmuxNextCompat
public import Foundation

/// The helpers a person can open by name, from Settings > Helper Apps and the palette's "Open Helper…": the sample
/// helper this build carries (scripts/cmux-next/bundle-remote-layer-sample.sh, every build since cmux#79207's
/// follow-up), then each one the person added. Naming one grants nothing: `remoteLayer.open {helper}` starts it
/// through the same admission as a path (``RemoteLayerControlMethods/admission(_:panes:asker:)``), and the sample is
/// cmux's own code only from inside this app's bundle, by its signature (``RemoteLayerOwnCode``).
extension RemoteLayerPanes {
    /// The id the sample helper is listed and opened by.
    public nonisolated static let sampleID = "cmux.sample"

    /// `remoteLayer.helpers.openable`'s rows: `{id, name, path, bundled}`, the sample first when its file is in
    /// `appBundle`, then each added helper as `remoteLayer.helpers.list` gives it. Off the main thread: it may read
    /// the Keychain.
    /// `badges`: the count on each helper's tabs, added, by its path (``RemoteLayerBadges``); each row says its `badge` (0: none).
    @concurrent public nonisolated static func openable(_ approvals: RemoteLayerHelperApprovals, appBundle: URL,
                                                        badges: [String: Int] = [:]) async -> [[String: Any]] {
        var rows: [[String: Any]] = []
        let sample = sample(in: appBundle).path
        if FileManager.checked.isExecutableFile(atPath: sample) {
            rows.append(["id": sampleID, "name": RemoteLayerStrings.sampleName, "path": sample, "bundled": true, "badge": badges[sample] ?? 0])
        }
        for entry in await approvals.all() {
            rows.append(RemoteLayerHelperApprovals.json(entry).merging(["bundled": false, "badge": badges[entry.path] ?? 0]) { $1 })
        }
        return rows
    }

    /// The helper `query` names (``sampleID``, else an added helper's id, path or name) as the source a tab starts,
    /// nil when it names none.
    @concurrent public nonisolated static func source(helper query: String, approvals: RemoteLayerHelperApprovals, appBundle: URL,
                                                      arguments: [String] = []) async -> RemoteLayerHelperSource? {
        if query == sampleID {
            let sample = sample(in: appBundle).path
            return FileManager.checked.isExecutableFile(atPath: sample) ? .launch(path: sample, arguments: arguments) : nil
        }
        guard let entry = RemoteLayerHelperApprovals.find(query, in: await approvals.all()) else { return nil }
        return .launch(path: entry.path, arguments: arguments)
    }
}
