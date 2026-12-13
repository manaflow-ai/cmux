public import Foundation

/// Which build a DEV app is, in one line for its window chrome: the commit, the slot or tag, when it was built and
/// the branch or PR it came from (Leo, 2026-12-10: "you can roll back and clone and whatever the thing really
/// quickly. we want it to feel as ergonomic as an electron app"; a person switching between kept builds must see
/// which one runs). Read from the bundle's Info.plist: `CMUXCommit` and `CMUXCommitDirty` (reload.sh and the nightly
/// stamp them), `CMUXBranch` and `CMUXBuildTime` (reload.sh, tagged builds only). Nil for every build that is not
/// DEV, so NIGHTLY, RC, staging and Stable show nothing.
public struct DevBuildMark: Equatable, Sendable {
    public let commit: String?
    public let dirty: Bool
    public let slot: String?
    public let branch: String?
    public let built: Date?

    /// - Parameters:
    ///   - info: The bundle's Info.plist (`Bundle.main.infoDictionary`).
    ///   - identity: The running build's identity; only `.dev` makes a mark.
    public init?(info: [String: Any], identity: BuildIdentity) {
        // A cmux bundle only: a test host or a tool linking this module is no build of ours. A DEV id always has a
        // suffix (com.cmuxterm.app.debug[.tag]); the bare Classic id is Release, so the trailing dot loses nothing.
        guard identity.kind == .dev, let id = identity.bundleID, id.hasPrefix("com.cmuxterm.app.") else { return nil }
        commit = (info["CMUXCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        dirty = info["CMUXCommitDirty"] as? Bool ?? false
        slot = identity.tag.flatMap { $0.isEmpty ? nil : $0 }
        branch = (info["CMUXBranch"] as? String).flatMap(Self.branchLabel)
        built = (info["CMUXBuildTime"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    /// `refs/pull/12/head`, `pull/12/head` and `pr/12` read `PR #12`; `refs/heads/x` and `origin/x` read `x`;
    /// a detached HEAD reads nothing.
    static func branchLabel(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["refs/heads/", "refs/remotes/origin/", "origin/"] where name.hasPrefix(prefix) {
            name = String(name.dropFirst(prefix.count))
        }
        let parts = name.split(separator: "/")
        if let number = parts.last(where: { Int($0) != nil }),
           name.hasPrefix("refs/pull/") || name.hasPrefix("pull/") || name.hasPrefix("pr/") {
            return "PR #\(number)"
        }
        return name.isEmpty || name == "HEAD" ? nil : name
    }

    /// The mark's line, most telling first so a narrow sidebar cuts the branch last:
    /// `DEV 1a2b3c4* · warm-a · 05:40 · lane/my-fix`. The time is local, with the day when it is not today.
    public func line(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        var parts = ["DEV " + (commit.map { String($0.prefix(7)) + (dirty ? "*" : "") } ?? "(no commit)")]
        if let slot { parts.append(slot) }
        if let built {
            let style: Date.FormatStyle = calendar.isDate(built, inSameDayAs: now)
                ? Date.FormatStyle(date: .omitted, time: .shortened)
                : Date.FormatStyle(date: .abbreviated, time: .shortened)
            parts.append(built.formatted(style.locale(locale)))
        }
        if let branch { parts.append(branch) }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// The whole of it, for the accessibility label: the full commit, whether it had local edits, and the branch.
    public var details: String {
        var parts = ["DEV build", commit ?? "with no commit"]
        if dirty { parts.append("(with local edits)") }
        if let slot { parts.append("slot \(slot)") }
        if let branch { parts.append("from \(branch)") }
        if let built { parts.append("built \(ISO8601DateFormatter().string(from: built))") }
        return parts.joined(separator: " ")
    }
}
