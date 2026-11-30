public import Foundation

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
    private let sleep: @Sendable (Duration) async throws -> Void
    private var poll: Task<Void, Never>?

    public init(cli: @escaping @MainActor () async -> URL?,
                environment: @escaping @MainActor () -> [String: String] = { ProcessInfo.processInfo.environment },
                interval: Duration = .seconds(2),
                run: @escaping Runner = { try await SettingsCustomizeLibrary.run($0, $1, $2) },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.cli = cli
        self.environment = environment
        self.interval = interval
        self.run = run
        self.sleep = sleep
    }

    /// Whether a refresh loop runs (tests read it).
    public var isPolling: Bool { poll != nil }

    /// Starts refreshing when the page is seen; stops (cancels the loop) when it is not.
    public func setVisible(_ visible: Bool) {
        if visible {
            guard poll == nil else { return }
            poll = Task { [weak self, sleep, interval] in // task-owner: the Diagnostics page model; cancelled when the page hides or closes
                while !Task.isCancelled, let model = self {
                    await model.refresh()
                    do { try await sleep(interval) } catch { return } // cancelled: the page hid or closed
                }
            }
        } else {
            poll?.cancel()
            poll = nil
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
