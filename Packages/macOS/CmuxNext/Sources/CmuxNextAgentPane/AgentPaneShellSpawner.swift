import CmuxNextCompat
import Darwin
import Foundation

/// Owned off-main `posix_spawn` runner for ``AgentPaneShell``: validates the working directory,
/// creates the output pipe, and spawns the user's login shell off the main actor.
nonisolated struct AgentPaneShellSpawner: Sendable {
    let shell: String
    private let environmentEntries: [String]

    init(shell: String, environment: [String: String]) {
        self.shell = shell
        self.environmentEntries = environment.map { "\($0.key)=\($0.value)" }
    }

    @concurrent
    func spawn(_ command: String, folder: String) async throws(AgentPaneShell.Failure) -> (pid: pid_t, readFD: Int32) {
        var isDirectory: ObjCBool = false
        guard FileManager.checked.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw .folderMissing
        }
        var pipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipe) == 0 else { throw .spawnFailed(errno) }
        do {
            let pid = try spawnProcess(command, folder: folder, output: pipe[1])
            Darwin.close(pipe[1])
            return (pid, pipe[0])
        } catch {
            Darwin.close(pipe[0])
            Darwin.close(pipe[1])
            throw error
        }
    }

    private func spawnProcess(_ command: String, folder: String, output: Int32) throws(AgentPaneShell.Failure) -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw .spawnFailed(errno) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw .spawnFailed(errno) }
        defer { posix_spawnattr_destroy(&attributes) }
        let configured = "/dev/null".withCString { posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, $0, O_RDONLY, 0) } == 0
            && posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0
            && posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO) == 0
            && folder.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) } == 0
            // Its own process group, so Stop reaches what the command started; every other
            // descriptor of the app closes in the child.
            && posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0
            && posix_spawnattr_setpgroup(&attributes, 0) == 0
        guard configured else { throw .spawnFailed(EINVAL) }
        let arguments = [shell, "-l", "-c", command]
        var pid: pid_t = 0
        let status = Self.withCStrings(arguments) { argv in
            Self.withCStrings(environmentEntries) { envp in
                posix_spawn(&pid, shell, &actions, &attributes, argv, envp)
            }
        }
        guard status == 0 else { throw .spawnFailed(status) }
        return pid
    }

    private static func withCStrings<R>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
        let pointers = strings.map { strdup($0) } + [nil]
        defer { for pointer in pointers { free(pointer) } }
        return body(pointers)
    }
}
