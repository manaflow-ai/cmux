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
        guard !text.isEmpty, text.utf8.count <= maxLength else { return nil }
        if let sourceURL {
            guard ["http", "https"].contains(sourceURL.scheme?.lowercased() ?? ""),
                  let reach = BrowserHostReach(url: sourceURL), reach.isPublic else { return nil }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let singleLine = collapsedPreview(trimmed)

        if isEncodedOrHiddenPowerShell(lower) {
            return Finding(kind: .encodedPowerShell, preview: singleLine)
        }
        if isQuarantineBypassChain(lower) {
            return Finding(kind: .quarantineBypass, preview: singleLine)
        }
        if isRemoteScriptLauncher(lower) {
            return Finding(kind: .remoteScriptLauncher, preview: singleLine)
        }
        if isCaptchaObfuscatedCommand(trimmed, lower: lower) {
            return Finding(kind: .captchaObfuscation, preview: singleLine)
        }
        if isSuspiciousPipeToShell(lower) {
            return Finding(kind: .pipeToShell, preview: singleLine)
        }
        return nil
    }

    private static func isEncodedOrHiddenPowerShell(_ lower: String) -> Bool {
        let hasPowerShell = containsWord(lower, "powershell") || containsWord(lower, "powershell.exe")
            || containsWord(lower, "pwsh")
        let hasHiddenOrEncoded = lower.contains("-enc ") || lower.contains("-encodedcommand")
            || lower.contains("-w hidden") || lower.contains("-windowstyle hidden")
            || lower.contains("-ep bypass") || lower.contains("executionpolicy bypass")
        let hasDownloadExec = (lower.contains("irm ") || lower.contains("iwr ")
            || lower.contains("invoke-restmethod") || lower.contains("invoke-webrequest")
            || lower.contains("downloadstring") || lower.contains("frombase64string"))
            && (lower.contains("| iex") || lower.contains("|iex") || lower.contains("invoke-expression"))
        return (hasPowerShell && (hasHiddenOrEncoded || hasDownloadExec)) || hasDownloadExec
    }

    private static func isQuarantineBypassChain(_ lower: String) -> Bool {
        let stripsQuarantine = lower.contains("xattr -c") || lower.contains("xattr -cr")
            || lower.contains("xattr -d com.apple.quarantine") || lower.contains("xattr -rd com.apple.quarantine")
        guard stripsQuarantine else { return false }
        return lower.contains("curl ") || lower.contains("wget ") || lower.contains("http://")
            || lower.contains("https://") || lower.contains("chmod +x") || lower.contains("base64")
    }

    private static func isRemoteScriptLauncher(_ lower: String) -> Bool {
        if containsWord(lower, "mshta"), lower.contains("http://") || lower.contains("https://") {
            return true
        }
        if containsWord(lower, "osascript"), lower.contains("do shell script"),
           lower.contains("http://") || lower.contains("https://") || lower.contains("base64") || lower.contains("curl ") {
            return true
        }
        return false
    }

    private static func isCaptchaObfuscatedCommand(_ original: String, lower: String) -> Bool {
        let hasExec = lower.contains("curl ") || lower.contains("wget ") || lower.contains("powershell")
            || lower.contains("mshta ") || lower.contains("osascript") || lower.contains("base64")
            || lower.contains("| sh") || lower.contains("| bash") || lower.contains("| zsh")
        guard hasExec else { return false }
        let lureTokens = ["i am not a robot", "not a robot", "captcha", "verify human", "human verification",
                          "verification id", "verification code", "cloudflare verification"]
        let hasHashComment = lower.contains("#")
        let hasWidePadding = original.contains("        ")
        return hasHashComment && (lureTokens.contains(where: lower.contains) || (hasWidePadding && lower.contains("verify")))
    }

    private static func isSuspiciousPipeToShell(_ lower: String) -> Bool {
        let pipesToShell = lower.contains("| sh") || lower.contains("|sh")
            || lower.contains("| bash") || lower.contains("|bash")
            || lower.contains("| zsh") || lower.contains("|zsh")
            || lower.contains("| python") || lower.contains("| osascript")
        guard pipesToShell else { return false }
        // Base64-decoded payload piped straight into a shell is a hallmark of ClickFix.
        if lower.contains("base64 -d") || lower.contains("base64 --decode") {
            return true
        }
        // Remote fetch piped to shell with silent/temp/obfuscation flags (`curl -fsSL ... | sh`
        // with eval/nohup/disown/backgrounding or raw IPv4 URL).
        let hasDownloader = lower.contains("curl ") || lower.contains("wget ")
        guard hasDownloader else { return false }
        if lower.contains("nohup ") || lower.contains("disown") || lower.contains("/tmp/")
            || lower.contains("eval ") || containsRawIPURL(lower) {
            return true
        }
        return false
    }

    private static func containsRawIPURL(_ lower: String) -> Bool {
        for prefix in ["http://", "https://"] {
            var cursor = lower.startIndex
            while let scheme = lower.range(of: prefix, range: cursor..<lower.endIndex) {
                let after = lower[scheme.upperBound...]
                let hostEnd = after.firstIndex(where: { $0 == "/" || $0 == ":" || $0 == " " || $0 == "\"" || $0 == "'" }) ?? after.endIndex
                let host = String(after[..<hostEnd])
                let parts = host.split(separator: ".")
                if parts.count == 4 && parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && UInt8($0) != nil }) {
                    return true
                }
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
