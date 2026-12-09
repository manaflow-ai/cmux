import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeModel
import Foundation

/// What the startup check makes of its two daemon reads, failures included: pure functions of the answers
/// (``HomeChiefOnboardingProbe``), so a real fault and a previewed one read the same.
extension HomeChiefOnboardingChief {
    /// The check's answer for `probe`.
    /// - Parameters:
    ///   - probe: The two reads as they answered.
    ///   - catalog: The newest model catalog known (this read's, else an earlier one).
    ///   - running: The harness the Chief's brain runs on, for a daemon without the health call.
    static func setup(_ probe: HomeChiefOnboardingProbe, catalog: JSONValue?, running: String?) -> (setup: HomeChiefOnboardingSetup, winner: Winner?) {
        let rows: [JSONValue]
        switch probe.health {
        case .success(let health): rows = health
        case .failure(.unsupported):
            // An older daemon: Chief says what its brain runs on, with no account line and nothing to fix.
            return (HomeChiefOnboardingSetup(phase: .ready, winner: running ?? ChiefBackend.claude.id), nil)
        case .failure(let error):
            var setup = HomeChiefOnboardingSetup(phase: .failed)
            setup.failures = [failure(of: error)]
            return (setup, nil)
        }
        let connections = connections(rows)
        let winner = winner(connections, catalog: catalog)
        var setup = HomeChiefOnboardingSetup(phase: winner == nil ? .clean : .ready, connections: connections, winner: winner?.harness,
                                            winnerModel: winner?.modelName, winnerModelID: winner?.model)
        setup.failures = failures(rows, catalog: catalog, winner: winner?.harness, running: running)
        if case .failure(let error) = probe.catalog, error != .unsupported { setup.failures.append(failure(of: error)) }
        return (setup, winner)
    }

    /// The failure of a read that did not answer.
    static func failure(of error: HomeChiefProbeError) -> HomeChiefSetupFailure {
        switch error {
        case .unreachable(let text): HomeChiefSetupFailure(kind: .daemonUnreachable, detail: text, checkedAt: Date())
        case .timedOut(let text): HomeChiefSetupFailure(kind: .checkTimedOut, detail: text, checkedAt: Date())
        case .failed(let text): HomeChiefSetupFailure(kind: .checkFailed, detail: text, checkedAt: Date())
        case .unsupported: HomeChiefSetupFailure(kind: .checkFailed, checkedAt: Date())
        }
    }

    /// The failures Meet Chief shows, each a card. On a Mac where nothing can run a turn: one card, for the agent
    /// whose problem says the most, with the other agents as lines of it (the connect list above it has a row for
    /// each). With a default found: the agents the check prefers over it or equal to it, and the one that runs, when
    /// something other than "not installed" or "not signed in" is wrong with them (those two are a choice, not a
    /// fault, once another agent works).
    static func failures(_ rows: [JSONValue], catalog: JSONValue?, winner: String?, running: String?) -> [HomeChiefSetupFailure] {
        let order = preferred.map(\.harness)
        let entries = catalog?["harnesses"]?.arrayValue ?? []
        var found: [HomeChiefSetupFailure] = []
        var lines: [String: String] = [:]
        for harness in order {
            let name = HomeChiefFixPrompt.name(harness)
            let failure = failure(harness, row: rows.first { $0["id"]?.stringValue == harness },
                                  entry: entries.first { $0["harness"]?.stringValue == harness })
            if let failure {
                found.append(failure)
                lines[harness] = "\(name): \(HomeChiefFixPrompt.state(failure.kind))"
            } else {
                lines[harness] = "\(name): ready"
            }
        }
        guard let winner else {
            guard var first = found.first(where: { $0.kind != .notFound && $0.kind != .signedOut })
                ?? found.first(where: { $0.kind == .signedOut }) ?? found.first else { return [] }
            first.others = order.filter { $0 != first.harness }.compactMap { lines[$0] }
            return [first]
        }
        let reach = Set(order.prefix { $0 != winner } + [winner] + [running].compactMap { $0 })
        return found.filter { failure in
            guard let harness = failure.harness, reach.contains(harness) else { return false }
            return failure.kind != .notFound && failure.kind != .signedOut
        }
    }

    /// What is wrong with `harness`, nil when nothing is: from its health row (`path`, `version`, `problem`, `auth`,
    /// `authDetail`) and its catalog entry (`probeError`, an empty `models`).
    static func failure(_ harness: String, row: JSONValue?, entry: JSONValue?) -> HomeChiefSetupFailure? {
        var failure = HomeChiefSetupFailure(kind: .notFound, harness: harness,
                                            program: row?["program"]?.stringValue ?? HomeChiefFixPrompt.program(harness),
                                            version: row?["version"]?.stringValue, latest: row?["latest"]?.stringValue,
                                            path: row?["path"]?.stringValue, detail: row?["problem"]?.stringValue,
                                            login: row?["login"]?.stringValue, update: row?["update"]?.stringValue,
                                            checkedAt: row?["checkedAt"]?.doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) })
        guard let row, failure.path != nil else { return failure }
        if failure.version == nil, let problem = row["problem"]?.stringValue, !problem.isEmpty {
            failure.kind = .versionCheckFailed
            return failure
        }
        let authDetail = row["authDetail"]?.stringValue
        switch row["auth"]?.stringValue {
        case "signedOut":
            failure.kind = .signedOut
            failure.detail = authDetail
            return failure
        case "expired":
            failure.kind = .expired
            failure.detail = authDetail
            return failure
        case "unknown":
            if let authDetail, authDetail.localizedCaseInsensitiveContains("could not reach") {
                failure.kind = .providerUnreachable
                failure.detail = authDetail
                return failure
            }
        default: break
        }
        if let error = entry?["probeError"]?.stringValue, !error.isEmpty {
            failure.kind = probeKind(error)
            failure.detail = error
            return failure
        }
        if let models = entry?["models"]?.arrayValue, models.isEmpty {
            failure.kind = .modelsUnavailable
            failure.detail = "the model probe returned an empty list"
            return failure
        }
        return nil
    }

    /// The class of a model probe's error, read from the daemon's words (it sends no code for these).
    static func probeKind(_ text: String) -> HomeChiefSetupFailure.Kind {
        let text = text.lowercased()
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        if has("too old") { return .tooOld }
        // A usage limit before a rate limit (its text can hold a number that reads as 429), and the network before
        // a timeout ("connection timed out" is the network).
        if has("usage limit", "quota", "limit reached", "out of credits", "credit balance") { return .usageLimit }
        if has("rate limit", "rate-limit", "too many requests") || text.range(of: #"\b429\b"#, options: .regularExpression) != nil {
            return .rateLimited
        }
        if has("could not reach", "connection timed out", "network", "offline", "proxy", "dns") { return .providerUnreachable }
        if has("timed out", "timeout") { return .startTimedOut }
        return .modelsUnavailable
    }
}
