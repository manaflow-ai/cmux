public import CmuxNextCompat
public import Foundation

/// The helpers a person can open by name, from Settings > Helper Apps and the palette's "Open Helper…": the sample
/// helper this build carries (scripts/cmux-next/bundle-remote-layer-sample.sh, every build since cmux#79207's
/// follow-up), then each one the person added, then each one in the helpers folder (``helpersFolder(build:applicationSupport:)``). Naming one grants nothing: `remoteLayer.open {helper}` starts it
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
                                                        helpersFolder: URL? = nil, badges: [String: Int] = [:]) async -> [[String: Any]] {
        var rows: [[String: Any]] = []
        let sample = sample(in: appBundle).path
        if FileManager.checked.isExecutableFile(atPath: sample) {
            rows.append(["id": sampleID, "name": RemoteLayerStrings.sampleName, "path": sample, "bundled": true, "badge": badges[sample] ?? 0])
        }
        let added = await approvals.all()
        for entry in added {
            rows.append(RemoteLayerHelperApprovals.json(entry).merging(["bundled": false, "badge": badges[entry.path] ?? 0]) { $1 })
        }
        // The helpers folder's entries the person has not added yet (an added one is listed above, by its approval).
        let addedPaths = Set(added.map(\.path))
        for found in helpersFolder.map(inFolder) ?? [] where !addedPaths.contains(found.path) {
            rows.append(["id": found.id, "name": found.name, "path": found.path, "bundled": false, "inFolder": true, "badge": badges[found.path] ?? 0])
        }
        return rows
    }

    /// A helper found in the helpers folder: `folder:` and its entry's name, the name shown, the executable it starts.
    public struct FolderHelper: Equatable, Sendable {
        public let id: String
        public let name: String
        public let path: String
    }

    /// This build's helpers folder: `~/Library/Application Support/cmux-next/helpers`, a tagged build's
    /// `cmux-next/builds/<key>/helpers`. cmux lists what the person puts there and never writes a helper into it.
    public nonisolated static func helpersFolder(build: BuildIdentity = BuildIdentity(bundle: .main),
                                                 applicationSupport: URL = NextSupport.applicationSupportDirectory()) -> URL {
        build.appSupport(NextSupport(applicationSupport: applicationSupport).folder).appending(path: "helpers", directoryHint: .isDirectory)
    }

    /// Makes `folder` (``helpersFolder(build:applicationSupport:)``) when it is missing, off the main actor: Show
    /// Helpers Folder's `remoteLayer.helpers.folder` answers its path. It stays empty; cmux never writes a helper into it.
    @concurrent public static func makeHelpersFolder(_ folder: URL) async throws {
        try FileManager.checked.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// The folder's helpers by name: each `NAME.app` by its bundle's executable, each other executable file as it is,
    /// a folder `NAME/` by its one `.app` or executable inside. Hidden entries are skipped. Reads only; no folder, none.
    public nonisolated static func inFolder(_ folder: URL) -> [FolderHelper] {
        let files = FileManager.checked
        guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { return [] }
        var found: [FolderHelper] = []
        for entry in names.sorted() where !entry.hasPrefix(".") {
            let url = folder.appending(path: entry)
            let name = entry.hasSuffix(".app") ? String(entry.dropLast(4)) : entry
            guard let path = executable(at: url, files: files) ?? nested(in: url, files: files) else { continue }
            found.append(FolderHelper(id: "folder:\(entry)", name: name, path: path))
        }
        return found
    }

    private nonisolated static func executable(at url: URL, files: CheckedFileManager) -> String? {
        if url.pathExtension == "app" {
            // Read from its Info.plist each time (not Bundle's cache, which keeps a replaced app's old answer).
            let plist = url.appending(path: "Contents/Info.plist")
            guard let data = try? Data(blockingContentsOf: plist),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let name = info["CFBundleExecutable"] as? String,
                  !name.isEmpty, !name.contains("/") else { return nil }
            let path = url.appending(path: "Contents/MacOS/\(name)").path
            return files.isExecutableFile(atPath: path) ? path : nil
        }
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return files.isExecutableFile(atPath: url.path) ? url.path : nil
    }

    /// `helpers/NAME/`: the one helper inside it (its `.app` first), so a helper can keep its files beside it.
    private nonisolated static func nested(in url: URL, files: CheckedFileManager) -> String? {
        guard url.pathExtension != "app", let inner = try? files.contentsOfDirectory(atPath: url.path) else { return nil }
        let sorted = inner.filter { !$0.hasPrefix(".") }.sorted { ($0.hasSuffix(".app") ? 0 : 1, $0) < ($1.hasSuffix(".app") ? 0 : 1, $1) }
        return sorted.lazy.compactMap { executable(at: url.appending(path: $0), files: files) }.first
    }

    /// The helper `query` names (``sampleID``, else an added helper's id, path or name) as the source a tab starts,
    /// nil when it names none.
    @concurrent public nonisolated static func source(helper query: String, approvals: RemoteLayerHelperApprovals, appBundle: URL,
                                                      arguments: [String] = [], helpersFolder: URL? = nil) async -> RemoteLayerHelperSource? {
        if query == sampleID {
            let sample = sample(in: appBundle).path
            return FileManager.checked.isExecutableFile(atPath: sample) ? .launch(path: sample, arguments: arguments) : nil
        }
        if let entry = RemoteLayerHelperApprovals.find(query, in: await approvals.all()) {
            return .launch(path: entry.path, arguments: arguments)
        }
        // One in the helpers folder, by its id or name: its path's admission (the approval card) decides, as for a path.
        let found = helpersFolder.map(inFolder) ?? []
        guard let helper = found.first(where: { $0.id == query }) ?? found.first(where: { $0.name == query }) else { return nil }
        return .launch(path: helper.path, arguments: arguments)
    }
}
