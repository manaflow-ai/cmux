public import Foundation

/// Detects ClickFix social-engineering clipboard payloads written by untrusted
/// web pages (CMUX-2524): fake CAPTCHA / "Verify you are human" / update lures
/// that place an obfuscated shell command on the clipboard so the user pastes
/// it into a terminal or Run dialog.
public nonisolated struct ClickFixGuard: Sendable {
    public nonisolated init() {}
    public enum Kind: String, Hashable, Sendable {
        /// Encoded or hidden PowerShell downloader (`powershell -w hidden -enc ...`, `irm ... | iex`).
        case encodedPowerShell
        /// Remote download piped directly into a shell or combined with macOS quarantine removal.
        case pipeToShell
        /// Strips `com.apple.quarantine` (`xattr -c` / `xattr -d`) alongside a downloaded payload.
        case quarantineBypass
        /// `mshta http...`, `osascript -e 'do shell script ...'` with remote fetch or base64 decode.
        case remoteScriptLauncher
        /// Shell execution command padded with a fake verification/CAPTCHA comment lure.
        case captchaObfuscation
    }

    public struct Finding: Hashable, Sendable {
        public let kind: Kind
        /// Short single-line sanitized preview for the warning bar.
        public let preview: String

        public init(kind: Kind, preview: String) {
            self.kind = kind
            self.preview = preview
        }
    }

    private static let maxLength = 32_768

    /// Inspects clipboard `text` copied while `sourceURL` was active.
    /// Returns nil for local/first-party pages and benign developer snippets.
    public static func inspect(_ text: String, sourceURL: URL?) -> Finding? {
        if let sourceURL {
            guard ["http", "https"].contains(sourceURL.scheme?.lowercased() ?? ""),
                  let reach = BrowserHostReach(url: sourceURL), reach.isPublic else { return nil }
        }
        // Trim before enforcing the length cap so leading whitespace cannot evade inspection.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxLength else { return nil }
        let singleLine = collapsedPreview(trimmed)

        // Inspect line-by-line (joining backslash continuations) so unrelated
        // snippets copied from a long README/doc page are not cross-correlated.
        let segments = commandSegments(from: trimmed)
        for segment in segments {
            let lower = segment.lowercased()
            let normalized = collapseWhitespace(lower)
            if isEncodedOrHiddenPowerShell(normalized) {
                return Finding(kind: .encodedPowerShell, preview: singleLine)
            }
            if isQuarantineBypassChain(normalized) {
                return Finding(kind: .quarantineBypass, preview: singleLine)
            }
            if isRemoteScriptLauncher(normalized) {
                return Finding(kind: .remoteScriptLauncher, preview: singleLine)
            }
            if isCaptchaObfuscatedCommand(segment, lower: lower, normalized: normalized) {
                return Finding(kind: .captchaObfuscation, preview: singleLine)
            }
            if isSuspiciousPipeToShell(normalized) {
                return Finding(kind: .pipeToShell, preview: singleLine)
            }
        }
        return nil
    }

    private static func commandSegments(from trimmed: String) -> [String] {
        let rawLines = trimmed.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: true)
        var segments: [String] = []
        var current = ""
        for raw in rawLines {
            let line = String(raw)
            if current.isEmpty {
                current = line
            } else {
                current += " " + line
            }
            if current.hasSuffix("\\") {
                current.removeLast()
            } else {
                segments.append(current)
                current = ""
            }
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    private static func isEncodedOrHiddenPowerShell(_ norm: String) -> Bool {
        let hasPowerShell = containsWord(norm, "powershell") || containsWord(norm, "powershell.exe")
            || containsWord(norm, "pwsh")
        let hasHiddenOrEncoded = norm.contains("-enc ") || norm.contains("-encodedcommand")
            || norm.contains("-w hidden") || norm.contains("-windowstyle hidden")
            || norm.contains("-ep bypass") || norm.contains("executionpolicy bypass")
        let hasDownload = containsWord(norm, "irm") || containsWord(norm, "iwr")
            || norm.contains("invoke-restmethod") || norm.contains("invoke-webrequest")
            || norm.contains("downloadstring") || norm.contains("frombase64string")
        let hasIex = containsPipeTarget(norm, "iex") || norm.contains("invoke-expression")
        // Require either explicit powershell + hidden/encoded flags, or a
        // hidden/encoded/base64/downloadstring chain; plain `irm https://... | iex`
        // without obfuscation/hidden flags or raw IP is used by standard installers.
        let obfuscatedDownloadExec = hasDownload && hasIex
            && (hasHiddenOrEncoded || norm.contains("downloadstring") || norm.contains("frombase64string") || containsRawIPURL(norm))
        return (hasPowerShell && (hasHiddenOrEncoded || (hasDownload && hasIex))) || obfuscatedDownloadExec
    }

    private static func isQuarantineBypassChain(_ norm: String) -> Bool {
        guard containsWord(norm, "xattr") else { return false }
        let stripsQuarantine = norm.contains("com.apple.quarantine")
            || norm.contains("xattr -c") || norm.contains("xattr -cr") || norm.contains("xattr -rc")
            || norm.contains("xattr -r -c") || norm.contains("xattr -c -r")
        guard stripsQuarantine else { return false }
        return containsWord(norm, "curl") || containsWord(norm, "wget") || norm.contains("http://")
            || norm.contains("https://") || norm.contains("chmod +x") || containsWord(norm, "base64")
    }

    private static func isRemoteScriptLauncher(_ norm: String) -> Bool {
        if containsWord(norm, "mshta"), norm.contains("http://") || norm.contains("https://") {
            return true
        }
        if containsWord(norm, "osascript"), norm.contains("do shell script"),
           norm.contains("http://") || norm.contains("https://") || containsWord(norm, "base64") || containsWord(norm, "curl") {
            return true
        }
        return false
    }

    private static func isCaptchaObfuscatedCommand(_ original: String, lower: String, normalized: String) -> Bool {
        let hasExec = containsWord(normalized, "curl") || containsWord(normalized, "wget")
            || containsWord(normalized, "powershell") || containsWord(normalized, "mshta")
            || containsWord(normalized, "osascript") || containsWord(normalized, "base64")
            || containsPipeToShell(normalized) || containsProcessSubstShell(normalized)
        guard hasExec else { return false }
        let lureTokens = ["i am not a robot", "not a robot", "captcha", "verify human", "human verification",
                          "verification id", "verification code", "cloudflare verification"]
        let hasHashComment = lower.contains("#")
        let hasWidePadding = original.contains("        ")
        return hasHashComment && (lureTokens.contains(where: lower.contains) || (hasWidePadding && lower.contains("verify")))
    }

    private static func isSuspiciousPipeToShell(_ norm: String) -> Bool {
        let runsInShell = containsPipeToShell(norm) || containsProcessSubstShell(norm)
        guard runsInShell else { return false }
        // Base64-decoded payload piped straight into a shell is a hallmark of ClickFix.
        if norm.contains("base64 -d") || norm.contains("base64 -D") || norm.contains("base64 --decode") {
            return true
        }
        let hasDownloader = containsWord(norm, "curl") || containsWord(norm, "wget")
        guard hasDownloader else { return false }
        if containsWord(norm, "nohup") || containsWord(norm, "disown") || norm.contains("/tmp/")
            || containsWord(norm, "eval") || containsRawIPURL(norm) {
            return true
        }
        return false
    }

    private static func containsPipeToShell(_ norm: String) -> Bool {
        for shell in ["sh", "bash", "zsh", "python", "python3", "osascript"] {
            if containsPipeTarget(norm, shell) { return true }
        }
        return false
    }

    /// Matches `| <target>` or `|<target>` with a strict word boundary after `<target>`
    /// so `| shasum` or `| sha256sum` never match `| sh`.
    private static func containsPipeTarget(_ norm: String, _ target: String) -> Bool {
        var cursor = norm.startIndex
        while let pipe = norm[cursor...].firstIndex(of: "|") {
            var after = norm.index(after: pipe)
            while after < norm.endIndex, norm[after] == " " { after = norm.index(after: after) }
            if norm[after...].hasPrefix(target) {
                let end = norm.index(after, offsetBy: target.count)
                if end == norm.endIndex || !isWordChar(norm[end]) { return true }
            }
            cursor = norm.index(after: pipe)
        }
        return false
    }

    /// Matches `sh -c "$(curl ...)"`, `bash <(curl ...)`, `zsh <(wget ...)`, etc.
    private static func containsProcessSubstShell(_ norm: String) -> Bool {
        let hasSubshell = norm.contains("sh -c") || norm.contains("bash -c") || norm.contains("zsh -c")
            || norm.contains("bash <(") || norm.contains("zsh <(") || norm.contains("sh <(")
        return hasSubshell && (containsWord(norm, "curl") || containsWord(norm, "wget") || containsWord(norm, "base64"))
    }

    private static func containsRawIPURL(_ lower: String) -> Bool {
        for prefix in ["http://", "https://"] {
            var cursor = lower.startIndex
            while let scheme = lower.range(of: prefix, range: cursor..<lower.endIndex) {
                let after = lower[scheme.upperBound...]
                let hostEnd = after.firstIndex(where: { $0 == "/" || $0 == ":" || $0 == " " || $0 == "\"" || $0 == "'" || $0 == ")" }) ?? after.endIndex
                let host = String(after[..<hostEnd])
                if SafeBrowsingURL.ipv4(Array(host.utf8)) != nil { return true }
                cursor = scheme.upperBound
            }
        }
        return false
    }

    private static func containsWord(_ haystack: String, _ word: String) -> Bool {
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: word, range: searchStart..<haystack.endIndex) {
            let beforeOK = range.lowerBound == haystack.startIndex || !isWordChar(haystack[haystack.index(before: range.lowerBound)])
            let afterOK = range.upperBound == haystack.endIndex || !isWordChar(haystack[range.upperBound])
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "-"
    }

    private static func collapsedPreview(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        guard flat.count > 120 else { return flat }
        return String(flat.prefix(117)) + "…"
    }
}
