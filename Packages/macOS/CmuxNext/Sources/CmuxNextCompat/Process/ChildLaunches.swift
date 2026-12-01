package import Foundation

/// The child processes this app started at the launch sites that note them (every `cmux` CLI path:
/// ProcessRunner, CloudMachineIO, ChildProcess), counted by what they run (`cmux cloud api`, `ssh`, ...).
///
/// The NIGHTLY spawned `cmux cloud api` about 13 times a second while it sat idle (2026-11-30): each
/// child a process launch and a temp file, enough to keep fseventsd at 92 % CPU. `children.launches` (Release too)
/// reads these counts and scripts/cmux-next/perf-gate.py's `idle` scenario gates them: an idle app
/// starts no `cmux cloud api` child. Each launch site notes its child through
/// ``OpenDescriptors/noteBudgetSoon(launching:)``, so a new launch site counts as soon as it watches its
/// descriptors.
package final class ChildLaunches: Sendable {
    /// The app's one count, every launch site's.
    package static let shared = ChildLaunches()

    private let counts = Mutex<[String: Int]>([:])

    package init() {}

    /// Counts one launch of `process` (call it just before `run()`).
    package func note(_ process: Process) {
        note(executable: process.executableURL, arguments: process.arguments ?? [])
    }

    /// Counts one launch of `executable` with `arguments`, by ``key(executable:arguments:)``.
    package func note(executable: URL?, arguments: [String]) {
        let key = Self.key(executable: executable, arguments: arguments)
        counts.withLock { $0[key, default: 0] += 1 }
    }

    /// The executable's file name and its first two words that are not options: `cmux cloud api` for
    /// `cmux --socket S cloud api`. An option's value (`--socket S`) is skipped with it; `--name=value` is one word.
    package static func key(executable: URL?, arguments: [String]) -> String {
        var words = [executable?.lastPathComponent ?? "?"]
        var skipValue = false
        for argument in arguments {
            if words.count == 3 { break }
            if skipValue { skipValue = false; continue }
            if argument.hasPrefix("-") {
                // `--flag value`: the next word is the flag's value, not a subcommand. A lone `-x` takes none.
                skipValue = argument.hasPrefix("--") && !argument.contains("=")
                continue
            }
            words.append(argument)
        }
        return words.joined(separator: " ")
    }

    /// The counts so far; `reset` starts them again from zero.
    package func snapshot(reset: Bool = false) -> [String: Int] {
        counts.withLock { counts in
            let now = counts
            if reset { counts.removeAll() }
            return now
        }
    }
}
