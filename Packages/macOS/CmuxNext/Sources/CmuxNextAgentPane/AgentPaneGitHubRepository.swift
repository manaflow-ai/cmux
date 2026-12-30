import CmuxNextCompat
import CmuxNextWakeups
import Darwin
import Foundation

/// Reads the GitHub repository named by a workspace's `origin` remote.
///
/// A missing repository, a non-GitHub remote and a command failure all intentionally return nil:
/// callers then leave issue references as ordinary text.
public nonisolated struct AgentPaneGitHubRepository {
    enum LocalResolution: Equatable, Sendable {
        case resolved(String?)
        case fallbackToGit
    }

    public init() {}

    @concurrent public static func read(at path: String?) async -> String? {
        guard let path, path.hasPrefix("/"), !path.contains("\0") else { return nil }
        switch resolveLocally(at: path) {
        case .resolved(let repository):
            return repository
        case .fallbackToGit:
            let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/git"), ["-C", path, "remote", "get-url", "origin"])
            guard let outcome = try? await AsyncProcess().run(request), outcome.succeeded else { return nil }
            return parse(outcome.text)
        }
    }

    /// Reads `origin` directly from `.git/config` without spawning `/usr/bin/git` for standard
    /// repositories and non-repository folders, falling back to `git` when custom env overrides,
    /// config includes, quoted values, or global `insteadOf` rewrites may apply.
    static func resolveLocally(at path: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> LocalResolution {
        let gitOverrides = [
            "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE",
            "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"
        ]
        if gitOverrides.contains(where: { !(environment[$0] ?? "").isEmpty }) { return .fallbackToGit }
        var startStat = stat()
        guard stat(path, &startStat) == 0, (startStat.st_mode & S_IFMT) == S_IFDIR else { return .resolved(nil) }
        let crossFS = !(environment["GIT_DISCOVERY_ACROSS_FILESYSTEM"] ?? "").isEmpty
        guard let commonDir = findCommonDir(from: path, device: startStat.st_dev, crossFilesystem: crossFS) else {
            return .resolved(nil)
        }
        guard let configData = (try? Data(blockingContentsOf: URL(fileURLWithPath: commonDir + "/config"))) else { return .fallbackToGit }
        let config = String(decoding: configData, as: UTF8.self)
        switch parseOriginFromConfig(config) {
        case .fallbackToGit:
            return .fallbackToGit
        case .missing:
            return globalConfigMayRewriteOrInclude(environment: environment) ? .fallbackToGit : .resolved(nil)
        case .url(let remote):
            if globalConfigMayRewriteOrInclude(environment: environment) { return .fallbackToGit }
            return .resolved(parse(remote))
        }
    }

    private enum ConfigOrigin {
        case url(String)
        case missing
        case fallbackToGit
    }

    private static func findCommonDir(from path: String, device startDevice: dev_t, crossFilesystem: Bool) -> String? {
        var folder = AgentPaneProjectRepoReader.normalized(path)
        for _ in 0..<64 {
            if !crossFilesystem {
                var st = stat()
                guard stat(folder, &st) == 0, st.st_dev == startDevice else { return nil }
            }
            let dotGit = folder == "/" ? "/.git" : folder + "/.git"
            var dotGitStat = stat()
            if stat(dotGit, &dotGitStat) == 0 {
                if (dotGitStat.st_mode & S_IFMT) == S_IFDIR {
                    if regularFileExists(dotGit + "/HEAD") { return dotGit }
                } else if (dotGitStat.st_mode & S_IFMT) == S_IFREG,
                          let linkData = (try? Data(blockingContentsOf: URL(fileURLWithPath: dotGit))) {
                    let link = String(decoding: linkData, as: UTF8.self)
                    if let first = link.split(whereSeparator: \.isNewline).first, first.hasPrefix("gitdir:") {
                        let target = first.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                        let gitDir = AgentPaneProjectRepoReader.resolve(target, from: folder)
                        if regularFileExists(gitDir + "/HEAD") {
                            if let commonData = (try? Data(blockingContentsOf: URL(fileURLWithPath: gitDir + "/commondir"))) {
                                let common = String(decoding: commonData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                                if !common.isEmpty { return AgentPaneProjectRepoReader.resolve(common, from: gitDir) }
                            }
                            return gitDir
                        }
                    }
                }
            }
            let bareHead = folder == "/" ? "/HEAD" : folder + "/HEAD"
            let bareConfig = folder == "/" ? "/config" : folder + "/config"
            if regularFileExists(bareHead), let data = (try? Data(blockingContentsOf: URL(fileURLWithPath: bareConfig))),
               AgentPaneProjectRepoReader.isBare(String(decoding: data, as: UTF8.self)) {
                return folder
            }
            if folder == "/" { return nil }
            folder = (folder as NSString).deletingLastPathComponent
            if folder.isEmpty { return nil }
        }
        return nil
    }

    private static func regularFileExists(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    private enum SectionHeader {
        case originRemote
        case other
        case fallbackToGit
    }

    private static func parseSectionHeader(_ line: String) -> SectionHeader {
        guard let closeBracket = line.firstIndex(of: "]") else { return .fallbackToGit }
        let trailing = line[line.index(after: closeBracket)...].trimmingCharacters(in: .whitespaces)
        if !trailing.isEmpty && !trailing.hasPrefix("#") && !trailing.hasPrefix(";") { return .fallbackToGit }
        let inside = line[line.index(after: line.startIndex)..<closeBracket].trimmingCharacters(in: .whitespaces)
        guard !inside.isEmpty else { return .fallbackToGit }
        if let quoteStart = inside.firstIndex(of: "\"") {
            let section = inside[..<quoteStart].trimmingCharacters(in: .whitespaces).lowercased()
            if section == "include" || section == "includeif" { return .fallbackToGit }
            let afterOpen = inside.index(after: quoteStart)
            guard let quoteEnd = inside[afterOpen...].lastIndex(of: "\"") else { return .fallbackToGit }
            let afterClose = inside[inside.index(after: quoteEnd)...].trimmingCharacters(in: .whitespaces)
            guard afterClose.isEmpty else { return .fallbackToGit }
            let subsection = inside[afterOpen..<quoteEnd]
            if subsection.contains("\\") || subsection.contains("\"") { return .fallbackToGit }
            return section == "remote" && subsection == "origin" ? .originRemote : .other
        }
        let section = inside.lowercased()
        if section == "include" || section == "includeif" { return .fallbackToGit }
        return .other
    }

    private static func parseOriginFromConfig(_ config: String) -> ConfigOrigin {
        var inOrigin = false
        var foundURL: String?
        for raw in config.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") {
                switch parseSectionHeader(line) {
                case .originRemote: inOrigin = true
                case .other: inOrigin = false
                case .fallbackToGit: return .fallbackToGit
                }
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            if key == "insteadof" || key == "pushinsteadof" { return .fallbackToGit }
            if inOrigin, key == "url", foundURL == nil {
                let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                if value.contains("\"") || value.contains("\\") || value.contains("#") || value.contains(";") {
                    return .fallbackToGit
                }
                foundURL = value
            }
        }
        return foundURL.map(ConfigOrigin.url) ?? .missing
    }

    private static func globalConfigMayRewriteOrInclude(environment: [String: String]) -> Bool {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let xdg = (environment["XDG_CONFIG_HOME"]).flatMap { $0.isEmpty ? nil : $0 } ?? (home + "/.config")
        for candidate in [home + "/.gitconfig", xdg + "/git/config"] {
            if let data = (try? Data(blockingContentsOf: URL(fileURLWithPath: candidate))) {
                let text = String(decoding: data, as: UTF8.self)
                if text.range(of: "insteadof", options: .caseInsensitive) != nil { return true }
                if text.range(of: "[include", options: .caseInsensitive) != nil { return true }
            }
        }
        return false
    }

    private nonisolated static let slashSet = CharacterSet(charactersIn: "/")

    public static func parse(_ remote: String) -> String? {
        let value = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if value.hasPrefix("git@github.com:") {
            path = String(value.dropFirst("git@github.com:".count))
        } else if let url = URL(string: value), url.host?.lowercased() == "github.com" {
            path = url.path.trimmingCharacters(in: Self.slashSet)
        } else {
            return nil
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard components.count == 2 else { return nil }
        let owner = components[0]
        let repository = components[1].hasSuffix(".git") ? String(components[1].dropLast(4)) : components[1]
        guard validComponent(owner), validComponent(repository) else { return nil }
        return "\(owner)/\(repository)"
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}
