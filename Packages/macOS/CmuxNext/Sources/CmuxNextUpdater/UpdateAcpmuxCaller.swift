import CmuxNextCompat
import Foundation

/// The caller record the app's updater leaves for the acpmux daemon it is about to replace.
///
/// Sparkle swaps the app bundle, and the bundle's `bin/acpmux` with it, so the running daemon sees its
/// executable replaced and restarts itself (acpmux `daemon/exe_swap.rs`). That swap names who asked for
/// it from `<acpmux home>/update.caller`, which only acpmux's `host update` wrote; an update from the app
/// left no record and the swap said "caller unknown". The file's shape is acpmux's `update_caller.rs`
/// (`host`, `tool`, `session`, `from`, `to`; read when younger than ten minutes), and
/// `update_caller_tests.rs` parses this writer's exact output.
nonisolated enum UpdateAcpmuxCaller {
    /// The file's name, in an acpmux home.
    static let fileName = "update.caller"
    /// The words the swap's line shows after the host: "<host> app updater".
    static let tool = "app updater"

    /// The record's JSON: sorted keys, `session` null (no acpmux session runs the app's updater).
    static func record(host: String, fromBuild: String, toBuild: String) -> Data? {
        let object: [String: Any] = ["host": host, "tool": tool, "session": NSNull(), "from": fromBuild, "to": toBuild]
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// The kernel's host name (`gethostname`, no DNS lookup, unlike `ProcessInfo.hostName`).
    static func kernelHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "unknown" }
        return String(cString: buffer)
    }

    /// The machine's short lowercase name, as acpmux's `short(hostname())`.
    static func shortHostName(_ name: String) -> String {
        (name.split(separator: ".").first.map(String.init) ?? name).lowercased()
    }

    /// Every acpmux home an executable of this bundle's daemons runs in: the build's own home (the
    /// shared `~/.acpmux` for NIGHTLY), `ACPMUX_HOME` when set, and each Chief's own daemon home
    /// that exists (`~/.cmux/chief/<name>/acpmux`).
    static func homes(build: BuildIdentity, userHome: URL, environment: [String: String],
                      fileManager: FileManager = .default) -> [URL] {
        var homes = [build.acpmuxHome(userHome: userHome)]
        if let custom = environment["ACPMUX_HOME"], !custom.isEmpty {
            homes.append(URL(fileURLWithPath: custom, isDirectory: true))
        }
        let chiefs = BuildIdentity.chiefHomesRoot(userHome: userHome)
        let names = (try? fileManager.contentsOfDirectory(atPath: chiefs.path)) ?? []
        for name in names.sorted() {
            let home = chiefs.appendingPathComponent(name, isDirectory: true).appendingPathComponent("acpmux", isDirectory: true)
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: home.path, isDirectory: &isDirectory), isDirectory.boolValue { homes.append(home) }
        }
        var seen = Set<String>()
        return homes.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// Writes the record into each of `homes`, owner-only, by rename, so a reader never sees half of it.
    /// A home that cannot be written is skipped: the record is evidence, never a lock on the update.
    /// Returns the homes written.
    @discardableResult
    static func write(_ data: Data, to homes: [URL], fileManager: FileManager = .default) -> [URL] {
        var written: [URL] = []
        for home in homes {
            let file = home.appendingPathComponent(fileName, isDirectory: false)
            let temporary = home.appendingPathComponent("\(fileName).\(ProcessInfo.processInfo.processIdentifier)", isDirectory: false)
            do {
                try fileManager.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try (data + Data("\n".utf8)).blockingWrite(to: temporary)
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
                _ = try fileManager.replaceItemAt(file, withItemAt: temporary)
                written.append(home)
            } catch {
                try? fileManager.removeItem(at: temporary)
            }
        }
        return written
    }
}

extension UpdaterService {
    /// Sparkle is about to replace the bundle (and its `acpmux`): leave the record the daemon's swap
    /// names its caller from, before the install. Every install reaches ``updaterWillInstallUpdate(build:)``
    /// (a click, an idle one, one that installs at quit).
    func recordAcpmuxCaller(toBuild: String) {
        guard let data = UpdateAcpmuxCaller.record(host: UpdateAcpmuxCaller.shortHostName(UpdateAcpmuxCaller.kernelHostName()),
                                                   fromBuild: identity.build, toBuild: toBuild) else { return }
        // concurrency-allow: one ~150 byte write per acpmux home (a few), once per install, before the app quits.
        let written = UpdateAcpmuxCaller.write(data, to: acpmuxCallerHomes())
        log.append("acpmux update caller written to \(written.count) home(s) for \(toBuild)")
    }
}
