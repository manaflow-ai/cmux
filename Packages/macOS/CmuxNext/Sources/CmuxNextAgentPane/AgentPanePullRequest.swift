internal import CCmuxAgentPanePolicyFFI
import CmuxNextSettings
public import Foundation

/// What the host has for one pull request link, with the age of it. A card draws from the cache
/// and never waits on a read: a hover of a link the cache has gone stale on (one minute,
/// ``AgentReplyPullRequests``) starts a background refresh, so GitHub sees at most one read a minute for a link no
/// matter how often it is hovered, and the hover itself always draws at once from what is there
/// (Leo 2026-10-20: the old card called GitHub on every hover and ended up showing "GitHub rate
/// limit · resets 9:11 PM" instead of the pull request). A read that fails leaves the last good
/// answer in place, and the card says how old it is.
public nonisolated struct AgentPanePullRequestAnswer: Equatable, Sendable {
    /// The last answer gh gave about this link; nil when it has never answered.
    public var pullRequest: AgentPanePullRequest?
    /// When gh gave that answer, in seconds since 1970; nil with no answer.
    public var fetchedAt: Double?
    /// When the read that gave it began, in seconds since 1970: what it says was true then, so a
    /// pull request the chat closed after this reopens only for a read that began later.
    public var readFrom: Double?
    /// A read is running now, so the page asks the host again shortly instead of giving up.
    public var reading: Bool

    public init(pullRequest: AgentPanePullRequest? = nil, fetchedAt: Double? = nil, readFrom: Double? = nil,
                reading: Bool = false) {
        self.pullRequest = pullRequest
        self.fetchedAt = fetchedAt
        self.readFrom = readFrom
        self.reading = reading
    }
}

/// The pull request of a chat folder's branch, as the chat header's chip shows it (cx-tcwj, Codex
/// desktop's PR chip): read from `gh pr view --json` ``fields``. The chip's popover (cx-ncc.77.1)
/// shows the title, the review decision and each check; a pull request link's hover card
/// (`pr.inspect`) also shows its author.
public nonisolated struct AgentPanePullRequest: Equatable, Sendable {
    /// The `gh pr view --json` fields read.
    public static let fields = "url,number,title,state,isDraft,reviewDecision,mergeable,statusCheckRollup,createdAt,updatedAt,mergedAt,additions,deletions,changedFiles,files,labels,baseRefName,headRefName,baseRefOid,headRefOid,author"
    /// The most checks the popover lists.
    static let maximumChecks = 50
    /// The most labels the card shows; the rest are a "+N".
    static let maximumLabels = 12
    /// The most changed files kept (pull_request.rs `MAXIMUM_FILES`).
    static let maximumFiles = 600

    /// One check: its name, `passed`, `failed` or `pending`, and its run's page when that is https.
    public struct Check: Equatable, Sendable {
        public var name: String
        public var state: String
        public var url: String?
        /// This check fails the same way at the base branch's tip, so the pull request did not
        /// break it. False whenever nothing is known about the base, which is every `gh pr view`
        /// read: the card claims this only where it has the base's own answer.
        public var onBase: Bool

        public init(name: String, state: String, url: String?, onBase: Bool = false) {
            self.name = name
            self.state = state
            self.url = url
            self.onBase = onBase
        }
    }

    /// One changed file: its path and the lines it added and removed. The card's `+/−` hover adds
    /// these up by kind with the page's one file-kind classifier (webviews `src/fileKinds.ts`).
    public struct ChangedFile: Equatable, Sendable {
        public var path: String
        public var additions: Int
        public var deletions: Int

        public init(path: String, additions: Int, deletions: Int) {
            self.path = path
            self.additions = additions
            self.deletions = deletions
        }
    }

    /// Its checks summed: `failing` when any failed, else `pending` when any has not finished, else
    /// `passing`, or `none` without checks. A neutral check counts as passed. Counted over
    /// ``counted(_:)``: a skipped check and a run a newer run of the same check replaced are not
    /// counted at all; a cancelled run nothing replaced counts as failed.
    public struct Checks: Equatable, Sendable {
        public var state: String
        public var passed: Int
        public var total: Int
        /// How many of the failing checks fail at the base branch's tip too, so a reader can tell
        /// "3 failing" from "3 failing, all of them already red on feat-cmux-next". 0 when nothing
        /// is known about the base.
        public var failingOnBase: Int

        public init(state: String, passed: Int, total: Int, failingOnBase: Int = 0) {
            self.state = state
            self.passed = passed
            self.total = total
            self.failingOnBase = failingOnBase
        }
    }

    /// Always https.
    public var url: String
    public var number: Int
    public var title: String
    /// `open`, `draft`, `merged` or `closed`; an issue's is `open`, `closed` (completed) or
    /// `not_planned`.
    public var state: String
    /// What the link names: a pull request, or an issue (``AgentChatPullRequestReader/issueView(_:)``),
    /// which has no branches, checks or files.
    public var isIssue = false
    /// `approved`, `changes_requested`, `review_required`, or empty without a required review.
    public var review: String
    /// `mergeable`, `conflicting`, or empty while GitHub works it out.
    public var mergeable: String
    public var checks: Checks
    /// Each check, failed first, then running, then passed, at most ``maximumChecks``.
    public var checkList: [Check]
    /// When it was opened, last touched and merged, as GitHub's ISO 8601 text; empty when unknown
    /// or not merged. Agent PR cycle time runs between opened and merged (hq#1920).
    public var createdAt: String
    public var updatedAt: String
    public var mergedAt: String
    /// Lines added and removed; 0 when gh did not say.
    public var additions: Int
    public var deletions: Int
    /// Files changed as GitHub counts them, which can be more than ``files`` holds.
    public var changedFiles: Int
    /// Each changed file with its own counts, at most ``maximumFiles``.
    public var files: [ChangedFile]
    /// Its labels' names, at most ``maximumLabels``.
    public var labels: [String]
    /// The color of each of ``labels`` that has a valid one, by name: six hex digits with no `#`,
    /// as GitHub returns it (Leo 2026-11-07: "Are we able to pull the colors?"). A label with
    /// anything else is left out, and the card picks a color of its own for it.
    public var labelColors: [String: String]
    /// The branch it merges into and the branch it merges from; empty when gh did not say.
    public var baseRef: String
    public var headRef: String
    /// The commits of those branches (full ids): what a diff from commits already on this machine
    /// compares (``AgentChatPullRequestReader/diff(url:)``); empty when gh did not say.
    public var baseCommit: String
    public var headCommit: String
    /// Its author's GitHub login; empty when gh does not say.
    public var author: String
    /// Its author's avatar as GitHub links it (`avatarUrl(size: 48)`), kept only when it is on
    /// ``AgentReplyAvatars/host`` (``AgentReplyAvatars/allowedURL(_:)``); empty otherwise and from
    /// `gh pr view`, which does not read it. The page never gets this link: its CSP loads no
    /// remote image, so the host fetches the image and hands over ``authorAvatar``.
    public var authorAvatarURL: String
    /// That avatar as a `data:` URL, set by ``AgentReplyPullRequests`` when it holds the image;
    /// nil until then (Leo 2026-11-07: "can you not just also pull the GitHub icon for the profile
    /// picture?").
    public var authorAvatar: String?
    /// The head commit's check rollup as GitHub sums it (`SUCCESS`, `PENDING`, `FAILURE`, ...),
    /// upper-cased and followed by its checks counted by state when GitHub gave them
    /// (``AgentChatPullRequestReader/rollupFingerprint(_:)``); empty without checks and from
    /// `gh pr view`. The probe compares it
    /// (``AgentChatPullRequestReader/probeQuery(_:)``); the card does not read it.
    public var rollupState: String
    /// The base branch tip's rollup, the same way (``rollupState``), for the probe.
    public var baseRollupState: String
    /// Its comments, review comments included (GraphQL `totalCommentsCount`); nil when the read
    /// did not say, as a `gh pr view` does not (Session Info's Changes shows it beside a bubble).
    public var comments: Int?

    public init(url: String, number: Int, title: String = "", state: String, review: String = "", mergeable: String = "",
                checks: Checks, checkList: [Check] = [], createdAt: String = "", updatedAt: String = "", mergedAt: String = "",
                additions: Int = 0, deletions: Int = 0, changedFiles: Int = 0, files: [ChangedFile] = [],
                labels: [String] = [], baseRef: String = "", headRef: String = "", baseCommit: String = "",
                headCommit: String = "", author: String = "", comments: Int? = nil, labelColors: [String: String] = [:],
                authorAvatarURL: String = "", authorAvatar: String? = nil, rollupState: String = "",
                baseRollupState: String = "") {
        self.url = url
        self.number = number
        self.title = title
        self.state = state
        self.review = review
        self.mergeable = mergeable
        self.checks = checks
        self.checkList = checkList
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.mergedAt = mergedAt
        self.additions = additions
        self.deletions = deletions
        self.changedFiles = changedFiles
        self.files = files
        self.labels = labels
        self.baseRef = baseRef
        self.headRef = headRef
        self.baseCommit = baseCommit
        self.headCommit = headCommit
        self.author = author
        self.comments = comments
        self.labelColors = labelColors
        self.authorAvatarURL = authorAvatarURL
        self.authorAvatar = authorAvatar
        self.rollupState = rollupState
        self.baseRollupState = baseRollupState
    }

    /// Nil unless `ghView` is gh's answer with an https url and a number. Every rule that reads it
    /// (the draft state, the counted rollup, the base's reds, labels, files, commits) is
    /// cmux-agent-pane-policy's `pull_request_view` (pull_request.rs, parity corpus
    /// tests/cases/pull_request.json); Swift keeps only the avatar host check
    /// (``AgentReplyAvatars/allowedURL(_:)``). Every surface that shows this pull request's checks
    /// (Session Info's Changes, the card, the sidebar's marks) reads them from here.
    public init?(ghView: Data) {
        guard let reply = Self.policy("pull_request_view", body: ghView),
              let pr = reply["pullRequest"] as? [String: Any],
              let url = pr["url"] as? String, let number = (pr["number"] as? NSNumber)?.intValue else { return nil }
        let text = { (key: String) in pr[key] as? String ?? "" }
        let int = { (key: String) in (pr[key] as? NSNumber)?.intValue ?? 0 }
        let rows = { (key: String) in pr[key] as? [[String: Any]] ?? [] }
        self.init(url: url, number: number, title: text("title"), state: text("state"),
                  review: text("review"), mergeable: text("mergeable"),
                  checks: Self.checks(from: pr["checks"] as? [String: Any] ?? [:]),
                  checkList: rows("checkList").map(Self.check(from:)),
                  createdAt: text("createdAt"), updatedAt: text("updatedAt"), mergedAt: text("mergedAt"),
                  additions: int("additions"), deletions: int("deletions"), changedFiles: int("changedFiles"),
                  files: rows("files").map { ChangedFile(path: $0["path"] as? String ?? "",
                                                         additions: ($0["additions"] as? NSNumber)?.intValue ?? 0,
                                                         deletions: ($0["deletions"] as? NSNumber)?.intValue ?? 0) },
                  labels: pr["labels"] as? [String] ?? [],
                  baseRef: text("baseRef"), headRef: text("headRef"),
                  baseCommit: text("baseCommit"), headCommit: text("headCommit"), author: text("author"),
                  comments: (pr["comments"] as? NSNumber)?.intValue,
                  labelColors: pr["labelColors"] as? [String: String] ?? [:],
                  authorAvatarURL: (pr["avatarUrl"] as? String).flatMap(AgentReplyAvatars.allowedURL)?.absoluteString ?? "",
                  rollupState: text("rollupState"), baseRollupState: text("baseRollupState"))
        isIssue = pr["isIssue"] as? Bool ?? false
    }

    /// A check's identity across two commits: the workflow it belongs to, and its name
    /// (pull_request.rs `identity`). Job labels repeat across workflows, so the name alone would
    /// excuse a red the pull request does cause.
    static func identity(_ check: [String: Any]) -> String {
        (rollup("identity", [check])?["identities"] as? [String])?.first ?? ""
    }

    /// The ``identity(_:)`` of every check that a commit's own newest runs report as failed, for the
    /// base branch's tip (pull_request.rs `failing`). It errs toward failing to excuse a red, never
    /// excusing one wrongly: a cancelled or still running base run is never evidence.
    static func failing(_ rollup: [[String: Any]]) -> Set<String> {
        Set(Self.rollup("failing", rollup)?["identities"] as? [String] ?? [])
    }

    /// Each check run or commit status with its outcome, failed first, at most ``maximumChecks``
    /// (pull_request.rs `check_list`). A failing check whose ``identity(_:)`` is in `failingOnBase`
    /// is marked as the base branch's red.
    static func checkList(_ rollup: [[String: Any]], failingOnBase: Set<String> = []) -> [Check] {
        (Self.rollup("check_list", rollup, failingOnBase: failingOnBase)?["checkList"] as? [[String: Any]] ?? [])
            .map(check(from:))
    }

    /// The checks that count: each check's newest run, skipped runs dropped (pull_request.rs
    /// `counted`).
    static func counted(_ rollup: [[String: Any]]) -> [[String: Any]] {
        kept("counted", rollup)
    }

    /// Each workflow's newest run only, superseded runs dropped (pull_request.rs `latest_runs`).
    static func latestRuns(_ rollup: [[String: Any]]) -> [[String: Any]] {
        kept("latest_runs", rollup)
    }

    private static func kept(_ kind: String, _ rollup: [[String: Any]]) -> [[String: Any]] {
        (Self.rollup(kind, rollup)?["kept"] as? [NSNumber] ?? [])
            .map(\.intValue).filter(rollup.indices.contains).map { rollup[$0] }
    }

    /// The rollup summed: `failing`, `pending`, `passing` or `none`, with the failures the base
    /// branch's tip shares counted out (pull_request.rs `checks`).
    static func checks(_ rollup: [[String: Any]], failingOnBase: Set<String> = []) -> Checks {
        checks(from: Self.rollup("checks", rollup, failingOnBase: failingOnBase)?["checks"] as? [String: Any] ?? [:])
    }

    private static func checks(from row: [String: Any]) -> Checks {
        let int = { (key: String) in (row[key] as? NSNumber)?.intValue ?? 0 }
        return Checks(state: row["state"] as? String ?? "none", passed: int("passed"), total: int("total"),
                      failingOnBase: int("failingOnBase"))
    }

    private static func check(from row: [String: Any]) -> Check {
        Check(name: row["name"] as? String ?? "check", state: row["state"] as? String ?? "pending",
              url: row["url"] as? String, onBase: row["onBase"] as? Bool ?? false)
    }

    /// cmux-agent-pane-policy's `pull_request` op over a rollup: `{kind, rollup, failingOnBase?}`.
    private static func rollup(_ kind: String, _ rollup: [[String: Any]], failingOnBase: Set<String>? = nil) -> [String: Any]? {
        var request: [String: Any] = ["kind": kind, "rollup": rollup]
        if let failingOnBase { request["failingOnBase"] = failingOnBase.sorted() }
        guard JSONSerialization.isValidJSONObject(request),
              let body = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        return policy("pull_request", body: body)
    }

    /// One `cmux_agent_pane_policy_call`, its JSON reply as an object; nil on any refusal.
    private static func policy(_ op: String, body: Data) -> [String: Any]? {
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let code = body.withUnsafeBytes { raw in
            cmux_agent_pane_policy_call(nil, op, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        guard code == 0, let bytes = out.ptr, out.len > 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any]
    }

    var json: JSONValue {
        var object: [String: JSONValue] = ["url": .string(url), "number": JSONValue(number), "title": .string(title), "state": .string(state),
         "review": .string(review), "mergeable": .string(mergeable),
         "createdAt": .string(createdAt), "updatedAt": .string(updatedAt), "mergedAt": .string(mergedAt),
         "author": .string(author),
         "comments": comments.map { JSONValue($0) } ?? .null,
         "additions": JSONValue(additions), "deletions": JSONValue(deletions),
         "changedFiles": JSONValue(changedFiles),
         "baseRef": .string(baseRef), "headRef": .string(headRef),
         "labels": .array(labels.map { .string($0) }),
         "files": .array(files.map { file in
             .object(["path": .string(file.path), "additions": JSONValue(file.additions),
                      "deletions": JSONValue(file.deletions)])
         }),
         "checks": ["state": .string(checks.state), "passed": JSONValue(checks.passed), "total": JSONValue(checks.total),
                    "failingOnBase": JSONValue(checks.failingOnBase)],
         "checkList": .array(checkList.map { check in
             var row: [String: JSONValue] = ["name": .string(check.name), "state": .string(check.state)]
             if let url = check.url { row["url"] = .string(url) }
             // Only when true, so a card that knows nothing about the base says nothing.
             if check.onBase { row["onBase"] = .bool(true) }
             return .object(row)
         })]
        // Only when there are any, so a card with none draws its own colors and placeholder.
        if !labelColors.isEmpty { object["labelColors"] = .object(labelColors.mapValues { .string($0) }) }
        if let authorAvatar { object["authorAvatar"] = .string(authorAvatar) }
        // Only for an issue, so a pull request's answer reads as it always has.
        if isIssue { object["kind"] = .string("issue") }
        return .object(object)
    }
}
