import Darwin
import Foundation
import CmuxNextCompat

nonisolated extension AcpmuxVersionHandoff {
    /// Whose macOS privacy grants (Full Disk Access, Files and Folders) the daemon's agents get.
    /// macOS charges a process's protected-folder reads to its *responsible process*, a pid each
    /// child inherits at spawn. The daemon this app starts inherits this app, so its agents read
    /// `~/Documents` under the app's Full Disk Access. The daemon outlives the app on purpose (its
    /// chats are durable state), and once the app that started it exits, the responsible pid it
    /// carries names a process that is gone: macOS then charges the daemon, and every agent and
    /// tool it starts, to itself, an executable with no grant. A relaunched or updated app that
    /// kept using that daemon left every agent in a protected folder failing "getcwd: Operation not
    /// permitted" while the app had Full Disk Access (customer report, cmux 2.0.0 build 117). An
    /// update made it certain: the old daemon swaps to the new build itself (acpmux
    /// `daemon/exe_swap.rs`), so the new build's daemon is the old daemon's child, never the app's.
    /// `acpmux daemon shutdown`, after which the app started a fresh daemon, fixed it until the
    /// next relaunch.
    ///
    /// So a lookup that may start daemons hands off one whose responsible process is not this
    /// app's (agents kept, as for another build) and starts one that is. Only an app bundle that is
    /// its own responsible process judges this: a launch from Finder, the Dock or an update is; a
    /// test runner or a binary started from a shell is charged to its starter and has no grant of
    /// its own to pass on. A DEV build that runs its daemon under "cmux Files (dev)"
    /// (``FilesHost``) gives it that helper's grants on purpose, so it never judges either.
    struct Responsibility: Sendable {
        /// The responsible pid of a process; nil when it cannot be read.
        var responsibleFor: @Sendable (Int32) -> Int32?
        /// This app's pid.
        var app: @Sendable () -> Int32
        /// Whether this launch judges at all: an app bundle, not under a Files helper.
        var judges: @Sendable () -> Bool

        static let live = Responsibility(responsibleFor: Responsibility.responsiblePid,
                                         app: { getpid() }, judges: Responsibility.liveJudges)

        /// Never judges (a caller that has no app to compare with).
        static let off = Responsibility(responsibleFor: { _ in nil }, app: { getpid() }, judges: { false })

        /// Whether the daemon `status` describes is charged to another responsible process than
        /// this app. A daemon whose pid or responsible process cannot be read is kept, and so is
        /// one a newer launch of this app owns (``AcpmuxPersonKey/newerLaunchOwns(_:me:)``):
        /// taking it would make that launch take it back.
        func misattributed(_ status: AcpmuxStatus) -> Bool {
            guard judges(), let pid = status.pid, pid > 1 else { return false }
            let me = app()
            // This app is not its own responsible process: it has no grant of its own to pass on.
            guard responsibleFor(me) == me, let daemon = responsibleFor(pid) else { return false }
            guard daemon != me else { return false }
            return !AcpmuxPersonKey.newerLaunchOwns(status, me: me)
        }

        /// `responsibility_get_pid_responsible_for_pid` from libsystem (private, present since
        /// macOS 10.14, the reader acpmux `warm_shell.rs` uses too). A process whose responsible
        /// process exited reads as its own.
        @Sendable static func responsiblePid(_ pid: Int32) -> Int32? {
            guard let function = responsibleFunction else { return nil }
            let responsible = function(pid)
            return responsible > 0 ? responsible : nil
        }

        private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t
        private static let responsibleFunction: ResponsibleFunction? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
                return nil
            }
            return unsafeBitCast(symbol, to: ResponsibleFunction.self)
        }()

        /// An app bundle's launch, without the DEV Files helper (``FilesHost/current()``).
        @Sendable static func liveJudges() -> Bool {
            let bundle = Bundle.main.bundleURL.lastPathComponent
            // `<X>.app.bundle`: the clone macOS runs an app from while it updates it.
            return (bundle.hasSuffix(".app") || bundle.hasSuffix(".app.bundle")) && FilesHost.current() == nil
        }
    }
}
