public import CmuxNextCompat
public import Foundation

/// One run of the app's bundled `cmux` CLI (``BundledExecutable/cli(resources:work:)``) off the main
/// actor, bounded: the cmux Live actions (`cmux live start|stop`) and turning a code layer off after
/// a page did not start from it.
public struct BundledCLIRun {
    public init() {}
    /// Runs `cli` with `arguments` for at most `timeout`, keeping the last 64 KiB of each stream;
    /// nil when it could not start or did not finish in time.
    @concurrent public static func run(_ cli: URL, _ arguments: [String], timeout: Duration) async -> ProcessResult? {
        #if canImport(Darwin)
        return try? await ChildProcessRunner.run(executable: cli, arguments: arguments, environment: nil, timeout: timeout,
                                     outputTailBytes: 64 * 1024, clock: ContinuousClock())
        #else
        return nil
        #endif
    }

    /// The last line of `data`, nil when it has none.
    public nonisolated static func lastLine(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
    }

    /// Turns the code layer off with `cmux customize library off --code --reason REASON`, which
    /// records `reason` on the entry. Nil when it did; else why not (no CLI, its error, no finish).
    public static func turnCodeLayerOff(_ bundled: BundledExecutable, reason: String) async -> String? {
        guard let cli = await bundled.resolve() else { return "this build has no cmux CLI" }
        guard let result = await run(cli, ["customize", "library", "off", "--code", "--reason", reason], timeout: .seconds(30)) else {
            return "cmux customize library off --code did not finish"
        }
        guard result.status != 0 else { return nil }
        return lastLine(result.stderr) ?? "cmux customize library off --code exited \(result.status)"
    }

    /// Turns off every experiment layer past its bound with `cmux customize library expire`: a PR
    /// layer whose PR merged or closed, a code layer on longer than 24 hours, a hand-installed
    /// web-dev.json overlay as old. The CLI records each with its one command back, which
    /// `cmux customize library status` and `cmux version` print. Nil when it ran; else why not.
    public static func expireStaleLayers(_ bundled: BundledExecutable) async -> String? {
        guard let cli = await bundled.resolve() else { return "this build has no cmux CLI" }
        guard let result = await run(cli, ["customize", "library", "expire"], timeout: .seconds(30)) else {
            return "cmux customize library expire did not finish"
        }
        guard result.status != 0 else { return nil }
        return lastLine(result.stderr) ?? "cmux customize library expire exited \(result.status)"
    }

    /// What the app runs once at launch, off the main actor: stale layers off
    /// (``expireStaleLayers(_:)``), then every code layer checked against this app when the app's
    /// commit changed since the last refresh (``refreshIfAppChanged(_:)``, RFD 0038). In this order:
    /// both write library.json, and an expired layer needs no refresh.
    public static func atLaunch(_ bundled: BundledExecutable) async {
        _ = await bundled.resolve()
        _ = await expireStaleLayers(bundled)
        _ = await refreshIfAppChanged(bundled)
    }

    /// Runs `cmux customize library refresh --if-app-changed`: every code layer against this app,
    /// only when the app's commit is not the one refresh last ran on (the CLI keeps it in
    /// library.json and decides), so it runs once after an update and is quiet on every other
    /// start. Nil when it ran or had nothing to do; else why not.
    public static func refreshIfAppChanged(_ bundled: BundledExecutable) async -> String? {
        guard let cli = await bundled.resolve() else { return "this build has no cmux CLI" }
        guard let result = await run(cli, ["customize", "library", "refresh", "--if-app-changed"], timeout: .seconds(120)) else {
            return "cmux customize library refresh did not finish"
        }
        guard result.status != 0 else { return nil }
        return lastLine(result.stderr) ?? "cmux customize library refresh exited \(result.status)"
    }
}
