public import Foundation

/// The home an app reopened by `/usr/bin/open` keeps. `open` hands the caller's environment to the
/// app it starts (a relaunched app shows `_=/usr/bin/open` and the old
/// process's `HOME`), so an app running in a throwaway home (a CI drill sets `HOME`
/// and `CFFIXED_USER_HOME`) comes back in it, and the reopen passes the home on with `open --env`
/// as well. A home another account owns (`HOME=/var/root` from a root-started launch) is never
/// carried: it is replaced by the account's own home, also with `--env`, so the relaunched app and
/// its acpmux daemon read this account's files again (cmux#80848 guards the daemon itself). A
/// launch in the account's own home passes nothing, so its `open` argv is what it always was.
nonisolated public struct RelaunchHome {
    public nonisolated init() {}
    /// The variables that pick the app's home.
    public static let variables = ["HOME", "CFFIXED_USER_HOME"]

    /// `open` options (`--env NAME=VALUE` pairs) that keep the running app's home, or none when
    /// `HOME` is the account's home and `CFFIXED_USER_HOME` is unset. A value naming a folder
    /// another uid owns (`owner(path)` differs from `uid`) becomes `accountHome`. Callers pass them
    /// as positional shell arguments (`"$@"`), never inside the script text.
    public static func openArguments(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     accountHome: String? = RelaunchHome.accountHome(),
                                     uid: uid_t = getuid(),
                                     owner: (String) -> uid_t? = RelaunchHome.owner(of:)) -> [String] {
        let home = environment["HOME"]
        guard environment["CFFIXED_USER_HOME"] != nil || (home != nil && home != accountHome) else { return [] }
        return variables.flatMap { name -> [String] in
            guard let value = environment[name] else { return [] }
            guard isForeign(value, uid: uid, owner: owner) else { return ["--env", "\(name)=\(value)"] }
            return accountHome.map { ["--env", "\(name)=\($0)"] } ?? []
        }
    }

    /// Whether `path` is a folder another account owns. Root may use any home; a path that does
    /// not exist is a home this account is about to make, so it counts as its own.
    public static func isForeign(_ path: String, uid: uid_t = getuid(),
                                 owner: (String) -> uid_t? = RelaunchHome.owner(of:)) -> Bool {
        guard uid != 0, let found = owner(path) else { return false }
        return found != uid
    }

    /// The uid that owns `path`, nil when it cannot be read.
    public static func owner(of path: String) -> uid_t? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return info.st_uid
    }

    /// The account's home directory from the user database, which no environment variable changes.
    public static func accountHome() -> String? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        return String(cString: directory)
    }
}
