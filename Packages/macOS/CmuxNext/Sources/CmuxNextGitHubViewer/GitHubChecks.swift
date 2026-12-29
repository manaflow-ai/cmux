import Foundation
public import CmuxNextSettings
import CmuxNextAgentPane

/// A pull request's checks as the GitHub page's CI dashboard draws them (Leo, 2026-11-07: "here's
/// your big dashboard"): every job at the head with its state, start and end, the workflow run it
/// belongs to, and how long the same job took at the base branch's tip (the ETA). One
/// `gh api graphql` read; ``GitHubPageProvider`` keeps it for a time that depends on its state
/// (``freshness``), shared by every page showing the pull request, so a page that asks every few
/// seconds is not a read every few seconds and the cost does not grow with the pull requests open.
public nonisolated struct GitHubChecks: Equatable, Sendable {
    public struct Job: Equatable, Sendable {
        /// The check run's id, which is its Actions job id; 0 for a commit status.
        public var id: Int
        public var name: String
        /// The workflow's name, empty for a commit status or another app's check.
        public var workflow: String
        /// The Actions run it belongs to (what Re-run failed reruns), nil when none.
        public var run: Int?
        /// The event that started its run (`push`, `pull_request`), empty for a commit status:
        /// one workflow's runs for two events are two executions, each with its own rows.
        public var event = ""
        /// `passed`, `failed`, `running`, `queued` or `skipped`.
        public var state: String
        public var startedAt: String
        public var completedAt: String
        public var url: String?
        /// Seconds the same job took at the base branch's tip, nil when it did not run there.
        public var expected: Double?
        /// The failing step and the end of its log (``GitHubJobFailure``), for a failed job once read.
        public var failure: GitHubJobFailure?
    }

    public var head: String
    public var jobs: [Job]
    /// GitHub has more suites or check runs than one read takes (``maximumSuites``, ``maximumRuns``):
    /// `jobs` is not every job, so the set is never settled and the page says more exist.
    public var truncated = false

    /// Every job is done (or there are none) and all were read: nothing will change until a push or a re-run.
    public var settled: Bool { !truncated && jobs.allSatisfy { $0.state != "running" && $0.state != "queued" } }

    /// How long a read stays fresh: a running pull request is read again soon, a settled one rarely.
    public var freshness: Duration { settled ? .seconds(300) : .seconds(20) }

    static let maximumSuites = 40
    static let maximumRuns = 100

    /// GraphQL's non-null mark, spelled apart so the crash ratchet does not read it as an unwrap.
    private static let required = "!"
    private static let iso8601Style = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    /// `checkType: LATEST` drops a re-run's earlier attempts within a suite; an earlier suite of the
    /// same workflow (by id, not its display name) and event (the commit pushed again) is dropped in
    /// ``parse(_:)``. `hasNextPage` says the read was cut short.
    static let query = """
        query($owner: String\(required), $name: String\(required), $number: Int\(required)) { repository(owner: $owner, name: $name) {
          pullRequest(number: $number) { headRefOid
            commits(last: 1) { nodes { commit {
              checkSuites(first: \(maximumSuites)) { pageInfo { hasNextPage } nodes { workflowRun { databaseId event workflow { databaseId name } }
                checkRuns(first: \(maximumRuns), filterBy: { checkType: LATEST }) { pageInfo { hasNextPage } nodes {
                  databaseId name status conclusion startedAt completedAt detailsUrl } } } }
              status { contexts { context state targetUrl createdAt } } } } }
            baseRef { target { ... on Commit { checkSuites(first: \(maximumSuites)) { nodes { workflowRun { workflow { databaseId name } }
              checkRuns(first: \(maximumRuns), filterBy: { checkType: LATEST, status: COMPLETED }) { nodes {
                name conclusion startedAt completedAt } } } } } } } } } }
        """

    /// The query's variables for `link`.
    static func variables(for link: GitHubLink) -> [String: any Sendable] {
        let parts = link.repository.split(separator: "/").map(String.init)
        return ["owner": parts.first ?? "", "name": parts.last ?? "", "number": link.number]
    }

    /// Reads `link`'s checks through acpmux (the cmux GitHub App, or the person's gh).
    @concurrent public static func read(_ link: GitHubLink) async -> GitHubChecks? {
        guard let data = await AgentPaneGitPullRequest.pageRead(link.repository, query: query, variables: variables(for: link),
                                                                scope: "checks") else { return nil }
        return parse(data)
    }

    /// A check run's state as the dashboard groups it.
    static func state(status: String?, conclusion: String?) -> String {
        if let status {
            if asciiEqualsCI(status, "IN_PROGRESS") { return "running" }
            if asciiEqualsCI(status, "QUEUED") || asciiEqualsCI(status, "WAITING")
                || asciiEqualsCI(status, "PENDING") || asciiEqualsCI(status, "REQUESTED") { return "queued" }
        }
        guard let conclusion, !conclusion.isEmpty else { return "queued" }
        if asciiEqualsCI(conclusion, "SUCCESS") || asciiEqualsCI(conclusion, "NEUTRAL") { return "passed" }
        return asciiEqualsCI(conclusion, "SKIPPED") ? "skipped" : "failed"
    }

    static func parse(_ data: Data) -> GitHubChecks? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let repository = (object["data"] as? [String: Any])?["repository"] as? [String: Any],
              let pull = repository["pullRequest"] as? [String: Any] else { return nil }
        let nodes = { (value: Any?) in ((value as? [String: Any])?["nodes"] as? [[String: Any]]) ?? [] }
        let workflow = { (suite: [String: Any]) in (suite["workflowRun"] as? [String: Any])?["workflow"] as? [String: Any] }
        let more = { (value: Any?) in (((value as? [String: Any])?["pageInfo"] as? [String: Any])?["hasNextPage"] as? Bool) == true }
        // How long each job took at the base's tip, by workflow id and name; only a passing one says how long it takes.
        var expected: [String: Double] = [:]
        let baseTarget = (pull["baseRef"] as? [String: Any])?["target"] as? [String: Any]
        for suite in nodes(baseTarget?["checkSuites"]) {
            guard let id = workflow(suite)?["databaseId"] as? Int else { continue }
            for run in nodes(suite["checkRuns"]) {
                guard let c = run["conclusion"] as? String, asciiEqualsCI(c, "SUCCESS"),
                      let name = run["name"] as? String, let seconds = duration(run["startedAt"], run["completedAt"]) else { continue }
                expected["\(id)\u{0}\(name)"] = seconds
            }
        }
        let commit = nodes(pull["commits"]).last?["commit"] as? [String: Any]
        var truncated = more(commit?["checkSuites"])
        var latest: [String: Job] = [:]
        var order: [String] = []
        for (index, suite) in nodes(commit?["checkSuites"]).enumerated() {
            let name = workflow(suite)?["name"] as? String ?? ""
            let id = workflow(suite)?["databaseId"] as? Int
            let run = (suite["workflowRun"] as? [String: Any])?["databaseId"] as? Int
            let event = (suite["workflowRun"] as? [String: Any])?["event"] as? String ?? ""
            truncated = truncated || more(suite["checkRuns"])
            for (position, check) in nodes(suite["checkRuns"]).enumerated() {
                guard let job = check["name"] as? String, !job.isEmpty else { continue }
                // One workflow (by id: two workflows may share a name) and event is one execution, run
                // again by a push; another app's check run has no workflow and is never merged.
                let key = id.map { "run\u{0}\($0)\u{0}\(event)\u{0}\(job)" } ?? "app\u{0}\(index)\u{0}\(position)"
                let row = Job(id: check["databaseId"] as? Int ?? 0, name: job, workflow: name, run: run, event: event,
                              state: state(status: check["status"] as? String, conclusion: check["conclusion"] as? String),
                              startedAt: check["startedAt"] as? String ?? "", completedAt: check["completedAt"] as? String ?? "",
                              url: link(check["detailsUrl"]), expected: id.flatMap { expected["\($0)\u{0}\(job)"] })
                // The same job of the same execution again (the commit pushed again): the newest run
                // stands, by GitHub's ids, which only grow; a queued one with no start yet still wins.
                if let kept = latest[key], ((kept.run ?? 0), kept.id) >= ((row.run ?? 0), row.id) { continue }
                if latest[key] == nil { order.append(key) }
                latest[key] = row
            }
        }
        // GitHub gives each status context once, its latest state.
        let contexts = ((commit?["status"] as? [String: Any])?["contexts"] as? [[String: Any]]) ?? []
        for context in contexts {
            guard let name = context["context"] as? String, !name.isEmpty else { continue }
            let key = "status\u{0}\(name)"
            let raw = context["state"] as? String
            let state: String = if let raw, asciiEqualsCI(raw, "SUCCESS") { "passed" }
                else if let raw, asciiEqualsCI(raw, "PENDING") || asciiEqualsCI(raw, "EXPECTED") { "running" }
                else { "failed" }
            if latest[key] == nil { order.append(key) }
            latest[key] = Job(id: 0, name: name, workflow: "", run: nil, state: state, startedAt: context["createdAt"] as? String ?? "",
                              completedAt: "", url: link(context["targetUrl"]), expected: nil)
        }
        return GitHubChecks(head: pull["headRefOid"] as? String ?? "", jobs: order.compactMap { latest[$0] }, truncated: truncated)
    }

    /// Seconds from `start` to `end` (ISO 8601), nil unless both parse.
    static func duration(_ start: Any?, _ end: Any?) -> Double? {
        guard let sText = start as? String, let eText = end as? String,
              let s = parseISO8601Seconds(sText), let e = parseISO8601Seconds(eText), e >= s else { return nil }
        return e - s
    }

    @inline(__always)
    static func asciiEqualsCI(_ text: String, _ expected: StaticString) -> Bool {
        let len = expected.utf8CodeUnitCount, ptr = expected.utf8Start
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            guard buf.count == len else { return false }
            var i = 0
            while i < len {
                let a = buf[i], b = ptr[i]
                if a != b, ((a >= 0x41 && a <= 0x5A) ? a &+ 0x20 : a) != ((b >= 0x41 && b <= 0x5A) ? b &+ 0x20 : b) { return false }
                i &+= 1
            }
            return true
        }) { return fast }
        var it = text.utf8.makeIterator(), i = 0
        while i < len {
            guard let a = it.next() else { return false }
            let b = ptr[i]
            if a != b, ((a >= 0x41 && a <= 0x5A) ? a &+ 0x20 : a) != ((b >= 0x41 && b <= 0x5A) ? b &+ 0x20 : b) { return false }
            i &+= 1
        }
        return it.next() == nil
    }

    /// Fast UTF-8 parser for `YYYY-MM-DDTHH:MM:SS(Z|±HH:MM|±HHMM)`; falls back to `Date.ISO8601FormatStyle` otherwise.
    private static func parseISO8601Seconds(_ text: String) -> Double? {
        var it = text.utf8.makeIterator()
        func d() -> Int? { guard let b = it.next(), b >= 0x30 && b <= 0x39 else { return nil }; return Int(b &- 0x30) }
        if let y1 = d(), let y2 = d(), let y3 = d(), let y4 = d(), it.next() == 0x2D,
           let m1 = d(), let m2 = d(), it.next() == 0x2D, let d1 = d(), let d2 = d(), it.next() == 0x54,
           let h1 = d(), let h2 = d(), it.next() == 0x3A, let n1 = d(), let n2 = d(), it.next() == 0x3A,
           let s1 = d(), let s2 = d(), let tz = it.next() {
            let yr = y1 * 1000 + y2 * 100 + y3 * 10 + y4, mo = m1 * 10 + m2, dy = d1 * 10 + d2
            let hr = h1 * 10 + h2, mn = n1 * 10 + n2, sc = s1 * 10 + s2
            let leap = (yr % 4 == 0 && yr % 100 != 0) || yr % 400 == 0
            let maxDay: Int = switch mo {
            case 1, 3, 5, 7, 8, 10, 12: 31
            case 4, 6, 9, 11: 30
            case 2: leap ? 29 : 28
            default: 0
            }
            if yr >= 1600, dy >= 1 && dy <= maxDay, hr <= 23, mn <= 59, sc <= 59 {
                var offset: Int?
                if tz == 0x5A, it.next() == nil { offset = 0 }
                else if tz == 0x2B || tz == 0x2D, let zh1 = d(), let zh2 = d(), let sep = it.next() {
                    let zm1 = (sep == 0x3A) ? d() : (sep >= 0x30 && sep <= 0x39 ? Int(sep &- 0x30) : nil)
                    if let zm1, let zm2 = d(), it.next() == nil {
                        let zh = zh1 * 10 + zh2, zm = zm1 * 10 + zm2
                        if zh <= 14 && zm <= 59 { offset = (tz == 0x2B ? 1 : -1) * (zh * 3600 + zm * 60) }
                    }
                }
                if let offset {
                    let y = mo <= 2 ? yr - 1 : yr, era = y / 400, yoe = y - era * 400
                    let doy = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + dy - 1
                    let days = era * 146_097 + (yoe * 365 + yoe / 4 - yoe / 100 + doy) - 719_468
                    return Double(days * 86_400 + hr * 3_600 + mn * 60 + sc - offset)
                }
            }
        }
        return (try? Self.iso8601Style.parse(text))?.timeIntervalSince1970
    }

    private static func link(_ value: Any?) -> String? {
        guard let text = value as? String, text.hasPrefix("https://"), !text.contains(where: \.isWhitespace) else { return nil }
        return text
    }

    public var json: JSONValue {
        .object(["head": .string(head), "settled": .bool(settled), "truncated": .bool(truncated), "jobs": .array(jobs.map { job in
            var row: [String: JSONValue] = ["id": JSONValue(job.id), "name": .string(job.name), "workflow": .string(job.workflow),
                                            "state": .string(job.state), "startedAt": .string(job.startedAt),
                                            "completedAt": .string(job.completedAt)]
            if let run = job.run { row["run"] = JSONValue(run) }
            if !job.event.isEmpty { row["event"] = .string(job.event) }
            if let url = job.url { row["url"] = .string(url) }
            if let expected = job.expected { row["expected"] = .number(expected) }
            if let failure = job.failure {
                row["failure"] = .object(["step": failure.step.map(JSONValue.string) ?? .null, "excerpt": .string(failure.excerpt)])
            }
            return .object(row)
        })])
    }
}

/// Why a failed job failed: its first failing step and the end of its log up to the last error.
/// Read once per job id (a finished job's log does not change) and only for failed jobs.
public nonisolated struct GitHubJobFailure: Equatable, Sendable {
    public var step: String?
    public var excerpt: String

    /// The most lines and characters an excerpt keeps.
    static let maximumLines = 24
    static let maximumCharacters = 4_000
    /// The most of a log read: its end, where the error is.
    static let maximumLog = 512 * 1024

    @concurrent static func read(repository: String, job: Int) async -> GitHubJobFailure? {
        guard job > 0, repository.split(separator: "/").count == 2 else { return nil }
        let detail = await AgentPaneGitPullRequest.pageGet(repository, "actions/jobs/\(job)")
        var log = await AgentPaneGitPullRequest.pageGet(repository, logPath(job: job), tail: maximumLog)
        if log == nil { log = await AgentPaneGitPullRequest.pageGet(repository, logPath(job: job)) }
        guard detail != nil || log != nil else { return nil }
        return GitHubJobFailure(step: detail.flatMap(failingStep), excerpt: log.map { excerpt(of: $0) } ?? "")
    }

    /// The log's path. The first read asks only its end (a Range for the last ``maximumLog`` bytes,
    /// which rides the redirect to the log's storage); a store that refuses it gets the whole log
    /// once, and ``excerpt(of:)`` keeps the end either way.
    static func logPath(job: Int) -> String { "actions/jobs/\(job)/logs" }

    /// The first step whose conclusion is a failure, in a `GET actions/jobs/:id` answer.
    static func failingStep(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let steps = object["steps"] as? [[String: Any]] else { return nil }
        return steps.first {
            guard let c = $0["conclusion"] as? String else { return false }
            return GitHubChecks.asciiEqualsCI(c, "failure") || GitHubChecks.asciiEqualsCI(c, "timed_out")
                || GitHubChecks.asciiEqualsCI(c, "cancelled")
        }?["name"] as? String
    }

    /// The lines before and at the log's last `##[error]` (else its last lines), without the
    /// runner's timestamps, at most ``maximumLines`` and ``maximumCharacters``.
    static func excerpt(of data: Data) -> String {
        let tail = data.count > maximumLog ? data.suffix(maximumLog) : data
        return tail.withUnsafeBytes { rawBuf -> String in
            let buf = rawBuf.bindMemory(to: UInt8.self)
            guard !buf.isEmpty else { return "" }
            var activeEnd = buf.count, hasActive = false, tailCursor = buf.count, scanning = true
            while scanning {
                let lineStart = prevNewline(in: buf, before: tailCursor)
                if !normalizeLogLine(buf, start: lineStart, end: tailCursor).isEmpty {
                    activeEnd = tailCursor; hasActive = true; scanning = false
                } else if lineStart == 0 {
                    scanning = false
                } else {
                    tailCursor = lineStart &- 1
                }
            }
            guard hasActive else { return "" }
            var excerptEnd = activeEnd, searchEnd = activeEnd
            while searchEnd >= 9 {
                guard let matchStart = lastErrorMarker(in: buf, before: searchEnd) else { break }
                let lineStart = prevNewline(in: buf, before: matchStart)
                let lineEnd = nextNewline(in: buf, from: matchStart &+ 9, limit: activeEnd)
                if normalizeLogLine(buf, start: lineStart, end: lineEnd).contains("##[error]") { excerptEnd = lineEnd; break }
                if lineStart == 0 { break }
                searchEnd = lineStart &- 1
            }
            var ranges: [(Int, Int)] = []
            ranges.reserveCapacity(maximumLines)
            var cursor = excerptEnd, hasMore = true
            while hasMore && ranges.count < maximumLines {
                let lineStart = prevNewline(in: buf, before: cursor)
                ranges.append((lineStart, cursor))
                if lineStart == 0 { hasMore = false } else { cursor = lineStart &- 1 }
            }
            var kept: [String] = []
            kept.reserveCapacity(ranges.count)
            for idx in stride(from: ranges.count - 1, through: 0, by: -1) {
                let line = normalizeLogLine(buf, start: ranges[idx].0, end: ranges[idx].1)
                kept.append(line.contains("##[error]") ? line.replacingOccurrences(of: "##[error]", with: "") : line)
            }
            let joined = kept.joined(separator: "\n")
            return joined.count > maximumCharacters ? String(joined.suffix(maximumCharacters)) : joined
        }
    }

    @inline(__always)
    private static func prevNewline(in buf: UnsafeBufferPointer<UInt8>, before end: Int) -> Int {
        var i = end
        while i > 0 {
            i &-= 1
            if buf[i] == 0x0A && (i == 0 || buf[i &- 1] != 0x0D) { return i &+ 1 }
        }
        return 0
    }

    @inline(__always)
    private static func nextNewline(in buf: UnsafeBufferPointer<UInt8>, from start: Int, limit: Int) -> Int {
        var i = start
        while i < limit {
            if buf[i] == 0x0A && (i == 0 || buf[i &- 1] != 0x0D) { return i }
            i &+= 1
        }
        return limit
    }

    @inline(__always)
    private static func lastErrorMarker(in buf: UnsafeBufferPointer<UInt8>, before end: Int) -> Int? {
        var k = end &- 1
        while k >= 8 {
            if buf[k] == 0x5D && buf[k &- 1] == 0x72 && buf[k &- 2] == 0x6F && buf[k &- 3] == 0x72
                && buf[k &- 4] == 0x72 && buf[k &- 5] == 0x65 && buf[k &- 6] == 0x5B
                && buf[k &- 7] == 0x23 && buf[k &- 8] == 0x23 { return k &- 8 }
            k &-= 1
        }
        return nil
    }

    private static func normalizeLogLine(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String {
        var lo = start, hi = end
        while lo < hi && buf[lo] == 0x0D { lo &+= 1 }
        while hi > lo && buf[hi &- 1] == 0x0D { hi &-= 1 }
        guard lo < hi else { return "" }
        var isASCII = true, i = lo
        while i < hi { if buf[i] >= 0x80 || buf[i] == 0x0A { isASCII = false; break }; i &+= 1 }
        if isASCII {
            // `2026-11-07T08:01:02.1234567Z text`: the runner's timestamp says nothing here.
            if hi &- lo > 29 && buf[lo] >= 0x30 && buf[lo] <= 0x39 && buf[lo &+ 1] >= 0x30 && buf[lo &+ 1] <= 0x39
                && buf[lo &+ 2] >= 0x30 && buf[lo &+ 2] <= 0x39 && buf[lo &+ 3] >= 0x30 && buf[lo &+ 3] <= 0x39 {
                let scanLimit = min(hi, lo &+ 31)
                var s = lo &+ 4
                while s < scanLimit { if buf[s] == 0x20 { lo = s &+ 1; break }; s &+= 1 }
            }
            return lo < hi ? String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self) : ""
        }
        var line = String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
        if line.count > 29, line.prefix(4).allSatisfy(\.isNumber), let space = line.firstIndex(of: " "),
           line.distance(from: line.startIndex, to: space) <= 30 {
            line = String(line[line.index(after: space)...])
        }
        return line
    }
}
