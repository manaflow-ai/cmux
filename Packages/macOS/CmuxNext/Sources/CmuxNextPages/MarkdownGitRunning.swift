import CmuxNextCompat
import CmuxNextWakeups
import Foundation

/// What one `git` run printed on its output and how it exited.
public nonisolated struct MarkdownGitOutput: Equatable, Sendable {
    public var status: Int32
    public var output: String

    public init(status: Int32, output: String) {
        self.status = status
        self.output = output
    }
}

/// Runs read-only `git` commands for the Markdown omnibar and runbooks; tests may pass a fake.
public nonisolated protocol MarkdownGitRunning: Sendable {
    /// `git -C folder <arguments>`; nil when git did not run or ran past its deadline.
    func run(_ arguments: [String], in folder: String) async -> MarkdownGitOutput?
}

/// `/usr/bin/git` with no prompts and no optional locks (a status never takes the index lock an
/// editor or agent may hold), stopped at a deadline so a hung filesystem never holds the bar. Nobody
/// clicked for these reads, so the folder's repository runs no program of its own (`UntrustedGitRead`).
public nonisolated struct ProcessMarkdownGitRunner: MarkdownGitRunning {
    public var timeout: Duration = .seconds(5)

    public init(timeout: Duration = .seconds(5)) {
        self.timeout = timeout
    }

    @concurrent public func run(_ arguments: [String], in folder: String) async -> MarkdownGitOutput? {
        guard folder.hasPrefix("/"), !folder.contains("\0") else { return nil }
        guard let plain = UntrustedGitRead.environment(ProcessInfo.processInfo.environment) else { return nil }
        guard UntrustedGitRead.readsFiles(arguments) else {
            return await git(UntrustedGitRead.arguments(arguments, in: folder), plain)
        }
        // `config` exits 1 when the settings name no filter; any other failure leaves them unknown.
        guard let filters = await git(UntrustedGitRead.filterListing(in: folder), plain), [0, 1].contains(filters.status),
              let blanked = UntrustedGitRead.environment(plain, blanking: filters.output) else { return nil }
        return await git(UntrustedGitRead.arguments(arguments, in: folder), blanked)
    }

    private func git(_ arguments: [String], _ environment: [String: String]) async -> MarkdownGitOutput? {
        // Awaited without a thread (AsyncProcess); the timeout ends a hung run.
        let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/git"), arguments, environment: environment, timeout: timeout)
        guard let outcome = try? await AsyncProcess().run(request), outcome.exited else { return nil }
        return MarkdownGitOutput(status: outcome.status, output: outcome.text)
    }
}
