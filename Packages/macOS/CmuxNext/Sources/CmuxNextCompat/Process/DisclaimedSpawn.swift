#if canImport(Darwin)
package import Darwin

/// A child process started with `posix_spawn` and responsibility disclaimed, so macOS holds the child, not this app,
/// responsible for its privacy checks (TCC: Screen Recording, Accessibility, camera, microphone, files).
///
/// Without the disclaim macOS charges a child's checks to the app that started it: a child of cmux would use cmux's
/// own grants (cmux holds Screen Recording and Accessibility for Computer Use) and its prompts would name cmux. With
/// it, the child is checked, prompted for and listed by its own name. The Screen Sharing helper
/// (`SignedHelperLaunch`) and any-content panes' helpers (`RemoteLayerHelperLauncher`) start this way.
///
/// Only the descriptors in ``descriptors`` reach the child (`POSIX_SPAWN_CLOEXEC_DEFAULT`), and its environment is
/// ``environment`` alone.
package struct DisclaimedSpawn: Sendable, Equatable {
    package enum Failure: Error, Equatable {
        /// libsystem has no `responsibility_spawnattrs_setdisclaim`, or it refused: starting the child without it
        /// would make macOS attribute its privacy checks to this app, so it does not start.
        case disclaimUnavailable
        /// `posix_spawn` failed with this error number.
        case spawn(Int32)
    }

    /// What one of the child's descriptors is.
    package enum Descriptor: Sendable, Equatable {
        /// This process's descriptor, duplicated (`dup2`): the caller keeps and closes its own.
        case copy(Int32)
        /// This process's descriptor of the same number, kept as it is.
        case inherit
        /// `/dev/null`, read only.
        case nullInput
    }

    package var executable: String
    package var arguments: [String]
    package var environment: [String: String]
    /// The child's descriptors by number, set up in ascending order; every other descriptor is closed in the child.
    package var descriptors: [Int32: Descriptor]
    /// The child leads a process group of its own, so a signal to this process's group never reaches it.
    package var ownProcessGroup: Bool
    /// The child starts stopped, before any of its code runs (`POSIX_SPAWN_START_SUSPENDED`), so the caller can check
    /// the code the kernel loaded before it runs; `SIGCONT` starts it, `SIGKILL` ends it unrun.
    package var startSuspended: Bool

    package init(executable: String, arguments: [String], environment: [String: String], descriptors: [Int32: Descriptor],
                 ownProcessGroup: Bool = false, startSuspended: Bool = false) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.descriptors = descriptors
        self.ownProcessGroup = ownProcessGroup
        self.startSuspended = startSuspended
    }

    /// Starts the child; its pid. A blocking call (``blockingPosixSpawn(_:_:_:_:_:_:fileID:line:)``): spawn off the
    /// main thread. The caller reaps the child.
    package func spawn(fileID: StaticString = #fileID, line: UInt = #line) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (number, descriptor) in descriptors.sorted(by: { $0.key < $1.key }) {
            switch descriptor {
            case .copy(let source): posix_spawn_file_actions_adddup2(&actions, source, number)
            case .inherit: posix_spawn_file_actions_addinherit_np(&actions, number)
            case .nullInput: posix_spawn_file_actions_addopen(&actions, number, "/dev/null", O_RDONLY, 0)
            }
        }
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        return try withAttributes { attributes in
            var pid: pid_t = 0
            let status = blockingPosixSpawn(&pid, executable, &actions, attributes, argv, envp, fileID: fileID, line: line)
            guard status == 0 else { throw Failure.spawn(status) }
            return pid
        }
    }

    /// Runs `body` with the attributes ``spawn(fileID:line:)`` starts the child with: close-on-exec by default, the
    /// process group, stopped or not, and the disclaim. Throws ``Failure/disclaimUnavailable`` when the disclaim cannot be set.
    package func withAttributes<T>(_ body: (UnsafePointer<posix_spawnattr_t?>) throws -> T) throws -> T {
        guard let disclaim = Self.systemDisclaim else { throw Failure.disclaimUnavailable }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | (ownProcessGroup ? POSIX_SPAWN_SETPGROUP : 0)
                                                    | (startSuspended ? POSIX_SPAWN_START_SUSPENDED : 0)))
        if ownProcessGroup { posix_spawnattr_setpgroup(&attributes, 0) }
        guard disclaim(&attributes, true) == 0 else { throw Failure.disclaimUnavailable }
        return try body(&attributes)
    }

    typealias DisclaimFunction = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Bool) -> Int32

    /// libsystem's `responsibility_spawnattrs_setdisclaim`, resolved once; nil when missing. Swift does not import its
    /// header (it is not in the SDK), so it is found at run time.
    static let systemDisclaim: DisclaimFunction? = {
        // RTLD_DEFAULT is the C macro ((void *)-2), which Swift does not import.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return nil }
        return unsafeBitCast(symbol, to: DisclaimFunction.self)
    }()
}
#endif
