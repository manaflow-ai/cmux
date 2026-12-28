public import CmuxNextActions
public import CmuxNextDaemon
public import Foundation

/// The folder Open Files and Open Find as Pane open from a pane: the one the run's `path` names, else the pane's.
/// A folder of another machine (an SSH or Cloud workspace) is never read as a path on this Mac:
/// ``machineFolder(on:name:relativePath:)`` gives it or refuses.
public struct PaneFolderOpening {
    private let path: String?
    private let paneFolder: String?

    /// `path` is the run's own (a blank one names nothing); `paneFolder` is the pane's, on the pane's machine.
    public init(path: String?, paneFolder: String? = nil) {
        let path = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.path = path?.isEmpty == false ? path : nil
        self.paneFolder = paneFolder
    }

    /// Whether the run names a folder.
    public var namesPath: Bool { path != nil }

    /// The machine of `tab` of a pane of `home`. In a pane of this Mac that is another one for a Files tab of machine
    /// `tree`, for a terminal another session runs and for another machine's chat (`chat`; nil: this Mac's). A machine's
    /// daemon names only itself. Throws when the machine is not known.
    public static func machine(of tab: TabModel?, tree: String?, home: DaemonService, machine: (String) -> DaemonService?,
                               session: (String) -> DaemonService?, chat: (TabModel) throws -> DaemonService?) throws -> DaemonService {
        guard let tab else { return home }
        if tab.kind == .remoteTerminal || home.isLocal && tree != nil {
            guard let named = tree.flatMap(machine) ?? tab.remote.flatMap({ session($0.sessionID) }) else {
                throw ActionFailure(message: WorkspaceVerbStrings.machineNotConnected)
            }
            return named
        }
        return home.isLocal ? try chat(tab) ?? home : home
    }

    /// The folder on this Mac: `path` (`~` expanded, a relative one under `terminalFolder`, else home), else
    /// `terminalFolder`, else the pane's, else home.
    public func localFolder(under terminalFolder: URL?) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let path else { return terminalFolder ?? paneFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home }
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL }
        return (terminalFolder ?? home).appendingPathComponent(expanded, isDirectory: true).standardizedFileURL
    }

    /// The folder on `machine`: `path`, else the pane's. Throws why `machine` (`name`) cannot show it: it is
    /// offline, serves no files, no folder is known, or `path` is not absolute (`relativePath`).
    public func machineFolder(on machine: DaemonService, name: String?, relativePath: (String) -> String) throws(ActionFailure) -> URL {
        guard machine.store.isConnected else { throw ActionFailure(message: WorkspaceVerbStrings.machineNotConnected) }
        guard machine.supports(FileSystemReadRequest.requiredCapability ?? "") else {
            throw ActionFailure(message: RemoteFilePageFiles.remoteNoFiles(name ?? machine.machineID))
        }
        guard let folder = path ?? paneFolder else { throw ActionFailure(message: RefusalStrings.noWorkingDirectory) }
        guard folder.hasPrefix("/") else { throw ActionFailure(message: relativePath(folder)) }
        return URL(fileURLWithPath: folder, isDirectory: true)
    }
}

extension DaemonService {
    /// Opens the folder terminal `id` is in, else started in, asked of its daemon: a view hears only of a change after it attached.
    public func openFolder(ofTerminal id: ResourceID?, _ open: @escaping @MainActor (String) throws -> Void) -> ActionWork {
        Task {
            do {
                guard let folder = try await folder(ofTerminal: id) else { throw ActionFailure(message: RefusalStrings.noWorkingDirectory) }
                try open(folder)
                return nil
            } catch {
                return ActionWorkFailure(refusal: .unavailable, reason: (error as? ActionFailure)?.message ?? error.localizedDescription)
            }
        }
    }

    /// Nil when the daemon names none; throws ``WorkspaceVerbStrings/machineNotConnected`` when it does not answer.
    private func folder(ofTerminal id: ResourceID?) async throws -> String? {
        guard let id else { return nil }
        let selectors: [String: JSONValue] = ["machine": .string("current"), "session": .string("current"), "terminal": .string(id.rawValue)]
        let timeout = AgentPaneGitLink.fileStatTimeout // one cheap question to a machine too
        do {
            return try await perform("terminal.get") { try await $0.catalogOperation("terminal.get", params: selectors, mutation: false, timeout: timeout) }["cwd"]?.stringValue
        } catch DaemonError.command {
            return nil
        } catch {
            throw ActionFailure(message: WorkspaceVerbStrings.machineNotConnected)
        }
    }
}
