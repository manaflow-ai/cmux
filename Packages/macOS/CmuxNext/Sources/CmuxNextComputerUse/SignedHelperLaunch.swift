// SPDX-License-Identifier: GPL-3.0-or-later
import CmuxNextCompat
public import Darwin
public import Foundation

/// A signed helper app that holds its own macOS grants (Screen Recording, Accessibility):
/// copied out of this app's bundle
/// (``SignedHelperStaging``: macOS 26 checks Screen Recording for a helper inside an app
/// bundle as the outermost app) and started with responsibility disclaimed
/// (``DisclaimedSpawn``, in CmuxNextCompat), so macOS checks, prompts for and lists the helper by its own
/// name, never cmux. A grant then restarts at most the helper, never this app.
/// Used by the Screen Sharing helper (plans/cmux-next/screen-sharing-helper.md).
public nonisolated struct SignedHelperLaunch: Sendable {
    public enum Failure: Error, Equatable {
        /// libsystem has no `responsibility_spawnattrs_setdisclaim`: starting the helper without
        /// it would make macOS attribute its grants to cmux, so it does not start.
        case disclaimUnavailable
        case spawn(Int32)
    }

    private let staging: SignedHelperStaging

    /// The Screen Sharing helper's copy, at one fixed path per helper bundle id for every build.
    public static func screenSharing(bundleID: String = Bundle.main.bundleIdentifier ?? "com.cmuxterm.app.next",
                                     helperBundleID: String? = nil) -> SignedHelperLaunch {
        SignedHelperLaunch(staging: .screenSharing(bundleID: bundleID, helperBundleID: helperBundleID))
    }

    /// The CFBundleIdentifier of the helper bundle at `app`; nil when unreadable.
    public static func bundleIdentifier(of app: URL) -> String? {
        SignedHelperStaging.bundleIdentifier(app)
    }

    init(staging: SignedHelperStaging) {
        self.staging = staging
    }

    /// The verified copy of the helper app `source` to launch (made or replaced when the source
    /// changed); nil when it cannot be made or does not pass its signature check.
    @concurrent public func stage(_ source: URL) async -> URL? {
        await staging.stage(source)
    }

    /// posix_spawn `executable` with `arguments` and responsibility disclaimed (``DisclaimedSpawn``). Its stdin,
    /// stdout and stderr are `stdin`, `stdout` and `stderr` (the caller keeps and closes its own ends); no other
    /// descriptor reaches it. The environment is this process's. The caller reaps it (``reap(_:)``) or waits for it.
    public static func spawn(executable: URL, arguments: [String], stdin: Int32, stdout: Int32, stderr: Int32) throws -> pid_t {
        let spawn = DisclaimedSpawn(executable: executable.path, arguments: arguments, environment: ProcessInfo.processInfo.environment,
                                    descriptors: [STDIN_FILENO: .copy(stdin), STDOUT_FILENO: .copy(stdout), STDERR_FILENO: .copy(stderr)])
        do {
            return try spawn.spawn()
        } catch DisclaimedSpawn.Failure.spawn(let status) {
            throw Failure.spawn(status)
        } catch {
            throw Failure.disclaimUnavailable
        }
    }

    /// Reaps `pid` off the caller's thread when it exits, so it never stays a zombie.
    public static func reap(_ pid: pid_t) {
        let thread = Thread {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }
        thread.name = "signed-helper-reap"
        thread.start()
    }
}
