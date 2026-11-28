import Foundation

extension CloudMoveCLI.Answer {
    /// How one `link machine update` answer ended (cmux-tui `link/machine_update.rs`); the app maps it to its update policy's outcome.
    public enum UpdateVerdict: Sendable, Equatable {
        case handledElsewhere, current, busy, needsBinary, unsupported
        case updated(build: String?)
        case held(reason: String), rolledBack(reason: String), failed(reason: String)
    }

    /// The answer's ending. Final ones are recorded by the policy; `busy`, `needsBinary` and `held` are not, so a later connect or launch asks again.
    public var updateVerdict: UpdateVerdict {
        // A newer build than this app's (or the same tree): not this app's to replace, and not "on this app's build" either.
        if ok, notOlder { return .handledElsewhere }
        if ok { return updated ? .updated(build: build) : .current }
        let detail = error ?? errorCode ?? CloudMoveCLI.badAnswer
        switch errorCode {
        // Another update runs, its daemon did not answer, the CLI lost the machine before it read how the update ended, or the
        // new build is installed but the old daemon outlived SIGKILL (the next run stops it): nothing changed, asked again, no toast.
        case "machine_update_busy", "machine_unreachable", "machine_update_unresolved", "machine_update_pending":
            return .busy
        // A daemon on someone's own build from another path, or a start's own update past its bound: not this app's to replace,
        // nothing failed, nothing shows; the next launch (or start) asks again (no failure toast, since 2026-11-02).
        case "machine_update_foreign_daemon", .some(CloudMoveCLI.machineUpdateAbandoned):
            return .held(reason: detail)
        // This app carries no pinned machine build (a dev build), or its download failed.
        case "machine_update_unavailable", "machine_update_download_failed":
            return .needsBinary
        // Too old to update in place: no failure and no notice; Settings > Updates names what still works.
        case "machine_update_unsupported":
            return .unsupported
        case "machine_update_rolled_back":
            return .rolledBack(reason: detail)
        default:
            return .failed(reason: detail)
        }
    }
}
