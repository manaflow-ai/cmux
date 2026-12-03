public import Foundation
import CmuxNextWakeups

/// The Diagnostics page's state: the latest `cmux doctor --json` report, refreshed every
/// ``interval`` only while the page is seen (``setVisible(_:)``). A hidden or closed page runs
/// nothing and holds no timer; runs never overlap (the next starts ``interval`` after the last
/// ended). Every number is the CLI's (Rust, cmux-tui `cli/doctor`): this type runs it and keeps
/// what it said.
///
/// "Copy Report" puts `cmux doctor`'s table text on the pasteboard; "Save Bundle…" runs
/// `cmux doctor --bundle PATH`, the redacted file for a bug report (no tokens, no chat or
/// terminal contents: the CLI's redaction).
@MainActor
public final class DiagnosticsPageModel {
    /// What the page shows.
    public enum State: Equatable, Sendable {
        case loading
        case report(DoctorReport)
        /// The run failed: the CLI's message, or the app's when there is no CLI.
        case failed(String)
    }

    /// The bundled CLI, the CLI's environment, and the runner (tests pass their own).
    public typealias Runner = @Sendable (URL, [String], [String: String]) async throws -> (Int32, Data, Data)

    nonisolated static let reportArguments = ["doctor", "--json"]
    nonisolated static let textArguments = ["doctor"]
    nonisolated static func bundleArguments(_ path: String) -> [String] { ["doctor", "--bundle", path] }

    public private(set) var state: State = .loading
    /// Called on the main actor after each change of ``state``.
    public var onChange: (@MainActor () -> Void)?
    public let interval: Duration

    private let cli: @MainActor () async -> URL?
    private let environment: @MainActor () -> [String: String]
    private let run: Runner
    /// The next refresh's deadline (one-shot, rescheduled after each run ends).
    private let timer: DemandTimer
    private var visible = false
    private var running: Task<Void, Never>?

    public init(cli: @escaping @MainActor () async -> URL?,
                environment: @escaping @MainActor () -> [String: String] = { ProcessInfo.processInfo.environment },
                interval: Duration = .seconds(2),
                run: @escaping Runner = { try await SettingsCustomizeLibrary.run($0, $1, $2) },
                clock: any Clock<Duration> = ContinuousClock()) {
        self.cli = cli
        self.environment = environment
        self.interval = interval
        self.run = run
        timer = DemandTimer(owner: "page.diagnostics.refresh", clock: clock)
    }

    /// Whether the page refreshes (it is seen; tests read it).
    public var isPolling: Bool { visible }

    /// Starts refreshing when the page is seen; stops (cancels the run and the deadline) when it is not.
    public func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        if visible {
            tick()
        } else {
            timer.cancel()
            running?.cancel()
            running = nil
        }
    }

    /// One refresh, then the next deadline ``interval`` after it ended (runs never overlap).
    private func tick() {
        guard visible, running == nil else { return }
        running = Task { [weak self] in // task-owner: the Diagnostics page model; cancelled when the page hides or closes
            await self?.refresh()
            guard let self, !Task.isCancelled else { return }
            self.running = nil
            guard self.visible else { return }
            self.timer.schedule(after: self.interval, reason: "diagnostics refresh") { [weak self] in
                await self?.tick()
            }
        }
    }

    /// Runs `cmux doctor --json` once and keeps its report.
    public func refresh() async {
        let next: State
        switch await runCLI(Self.reportArguments) {
        case .success(let output):
            if let report = DoctorReport.decode(output) {
                next = .report(report)
            } else {
                next = .failed(Self.message(output) ?? DiagnosticsStrings.unreadable)
            }
        case .failure(let message):
            next = .failed(message)
        }
        guard !Task.isCancelled else { return }
        if next != state {
            state = next
            onChange?()
        }
    }

    /// `cmux doctor`'s readable table, or the message of its failure.
    public func reportText() async -> Result<String, DiagnosticsFailure> {
        switch await runCLI(Self.textArguments) {
        case .success(let output): .success(String(decoding: output, as: UTF8.self))
        case .failure(let message): .failure(DiagnosticsFailure(message: message))
        }
    }

    /// Writes the redacted bundle to `url` (`cmux doctor --bundle`).
    public func saveBundle(to url: URL) async -> Result<Void, DiagnosticsFailure> {
        switch await runCLI(Self.bundleArguments(url.path)) {
        case .success: .success(())
        case .failure(let message): .failure(DiagnosticsFailure(message: message))
        }
    }

    private enum Outcome { case success(Data), failure(String) }

    private func runCLI(_ arguments: [String]) async -> Outcome {
        guard let cli = await cli() else { return .failure(DiagnosticsStrings.noCLI) }
        do {
            let (status, output, errorOutput) = try await run(cli, arguments, environment())
            if status == 0 { return .success(output) }
            // `--json` failures print their envelope on stdout; others print a line on stderr.
            return .failure(Self.message(output) ?? Self.firstLine(errorOutput) ?? DiagnosticsStrings.unreadable)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// The message of a CLI error envelope (`{"ok": false, "error": {"message": ...}}`).
    nonisolated static func message(_ data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return nil }
        return (error["message"] as? String) ?? (error["code"] as? String)
    }

    nonisolated static func firstLine(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init)
    }
}

/// A Diagnostics action that did not work: the message the page shows.
public struct DiagnosticsFailure: Error, Equatable, Sendable {
    public var message: String
}
