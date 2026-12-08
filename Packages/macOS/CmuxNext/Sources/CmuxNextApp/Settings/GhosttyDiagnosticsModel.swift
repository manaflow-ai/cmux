import Foundation
import Observation
import os
import CmuxNextTerminal
import CmuxNextCompat

/// The R92 diagnostics of the applied Ghostty config, kept current: read
/// again on every config change (`GhosttyRuntime.configDidChange`).
///
/// The keys and keybind actions cmux does not apply go to the app log
/// (subsystem `com.cmuxterm.app.next`, category `ghostty.config`), once per
/// distinct list, never to Settings: a person asked "what is the point of
/// this?" about the Settings card that listed them (2026-12-08). The same
/// list stays on demand through the socket's `ghostty.diagnostics`
/// (`cmux ghostty diagnostics`). The Theme section's notice reads
/// `colorOverrides` (host lists `theme_overrides`).
@MainActor @Observable
final class GhosttyDiagnosticsModel {
    static let shared = GhosttyDiagnosticsModel()

    /// The theme colors the user's Ghostty files set themselves, which no theme can change (the
    /// Theme section's notice). Read with the config, so current at once.
    private(set) var colorOverrides: [GhosttyColorOverride] = []
    /// The findings last written to the log; nil before the first read finished.
    @ObservationIgnored private(set) var logged: [GhosttyConfigDiagnostic]?

    @ObservationIgnored private let read: @MainActor () -> GhosttyConfigDiagnosticsSnapshot?
    @ObservationIgnored private let log: @MainActor ([GhosttyConfigDiagnostic]) -> Void
    @ObservationIgnored private var observer: MainActorObservation?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "ghostty.config")

    init(read: @escaping @MainActor () -> GhosttyConfigDiagnosticsSnapshot? = { GhosttyRuntime.shared.configDiagnosticsSnapshot },
         log: @escaping @MainActor ([GhosttyConfigDiagnostic]) -> Void = GhosttyDiagnosticsModel.write,
         notifications: NotificationCenter = .default) {
        self.read = read
        self.log = log
        refresh()
        observer = MainActorObservation(GhosttyRuntime.configDidChange, center: notifications) { [weak self] in
            self?.refresh()
        }
    }

    /// Reads the applied config again; the keybind lines are read off the
    /// main actor, and only the newest read is kept. A list equal to the one
    /// last logged is not logged again (a reload that changed nothing here).
    func refresh() {
        generation += 1
        let current = generation
        guard let snapshot = read() else {
            colorOverrides = []
            return
        }
        if snapshot.colorOverrides != colorOverrides { colorOverrides = snapshot.colorOverrides }
        // task-owner: one read per config change; a newer read supersedes it (generation).
        pending = Task { [weak self] in
            let found = await snapshot.diagnostics()
            guard let self, self.generation == current, found != self.logged else { return }
            self.logged = found
            self.log(found)
        }
    }

    /// One log line per finding (`log show --predicate 'category == "ghostty.config"'`).
    static func write(_ diagnostics: [GhosttyConfigDiagnostic]) {
        guard !diagnostics.isEmpty else {
            logger.info("Ghostty config: every line applies")
            return
        }
        for line in lines(diagnostics) {
            logger.notice("Ghostty config not applied: \(line, privacy: .public)")
        }
    }

    /// The log text of each finding: where, what, and why (the
    /// `ghostty.diagnostics` fields).
    nonisolated static func lines(_ diagnostics: [GhosttyConfigDiagnostic]) -> [String] {
        diagnostics.map { diagnostic in
            var parts: [String] = []
            if let file = diagnostic.file {
                let path = (file as NSString).abbreviatingWithTildeInPath
                parts.append(diagnostic.line.map { "\(path):\($0)" } ?? path)
            }
            parts.append("\(diagnostic.kind.rawValue) \(diagnostic.name)")
            if let support = diagnostic.support {
                parts.append(support.replacement.map { "\(support.reason.rawValue), use \($0)" } ?? support.reason.rawValue)
            }
            return parts.joined(separator: " ")
        }
    }
}
