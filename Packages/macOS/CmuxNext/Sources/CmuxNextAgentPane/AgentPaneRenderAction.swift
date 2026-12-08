import CmuxNextPages
import Darwin
public import Foundation

/// Hosts modal re-entrancy guards, visibility checks, and generative UI confirmation hooks so
/// `AgentPaneModel` stays lean.
@MainActor
public final class AgentPaneModalHost {
    /// Unified re-entrancy guard preventing concurrent/stacked `NSOpenPanel` pickers across
    /// `workspace.chooseFolder`, `chat.folder.choose`, and `chat.attach.choose`.
    var pickerInFlight = false
    /// Re-entrancy guard allowing at most one generative UI confirmation sheet at a time.
    var renderActionInFlight = false
    /// Returns whether this pane is currently shown to the person; wired by `AgentPaneView` so
    /// hidden background tabs cannot pop native pickers or confirmation sheets.
    public var isShownForModal: (@MainActor () -> Bool)?
    /// Presents the native AppKit confirmation sheet for a generative UI action; nil refuses.
    public var onConfirmRenderAction: (@MainActor (AgentPaneRenderActionConfirmation) async -> Bool)?
    /// Opens an `http(s)` URL confirmed from a generative UI action.
    public var onOpenRenderURL: (@MainActor (URL) -> Void)?
    /// Opens a read-only `cmux://` app link confirmed from a generative UI action; tests replace it.
    public var openRenderAppLink: @MainActor (URL) -> Bool = { LinkRouter.shared.appLink($0, .init()) }
    /// Dismisses any active generative UI confirmation panel (called when the pane closes or detaches).
    var onDismissRenderAction: (@MainActor () -> Void)?

    public func dismissActiveConfirmation() {
        onDismissRenderAction?()
    }

    public init() {}
}

/// A validated action requested from an isolated, offline generative UI frame
/// (`AgentPaneRenderFrame` / `PageArtifactFrame`). All authorization and native confirmation
/// happen in Swift; nothing (neither stdout/stderr nor host error detail) is returned to the iframe.
public nonisolated enum AgentPaneRenderActionRequest: Equatable, Sendable {
    case runCommand(command: String, cwd: String?, sessionId: String?)
    case openUrl(url: String, sessionId: String?)

    static let runCommandMethod = "renderAction.runCommand"
    static let openUrlMethod = "renderAction.openUrl"
    static let methods: Set<String> = [runCommandMethod, openUrlMethod]

    init?(method: String, params: [String: Any]?) {
        let sessionId = (params?["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        switch method {
        case Self.runCommandMethod:
            guard let command = params?["command"] as? String else { return nil }
            let cwd = (params?["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            self = .runCommand(command: command, cwd: cwd, sessionId: sessionId)
        case Self.openUrlMethod:
            guard let url = params?["url"] as? String else { return nil }
            self = .openUrl(url: url, sessionId: sessionId)
        default:
            return nil
        }
    }
}

/// The verified payload displayed in the native AppKit confirmation sheet before execution.
public nonisolated enum AgentPaneRenderActionConfirmation: Equatable, Sendable {
    case runCommand(command: String, cwd: String)
    case openUrl(url: URL, displayURL: String, warning: String?, isAppLink: Bool)
}

/// Strict validation and anti-spoofing rules for generative UI actions.
nonisolated enum AgentPaneRenderActionValidator {
    static let maximumCommandBytes = 2048
    static let maximumCommandLines = 32
    static let maximumConsecutiveBlankLines = 3
    static let maximumConsecutiveSpaces = 7
    static let dialogScrollLineThreshold = 8
    static let dialogScrollCharThreshold = 600
    static let maximumURLBytes = 2048
    static let maximumCwdBytes = 4096

    /// Strictly read-only `cmux://` hosts permitted from generative UI `openUrl`.
    /// Excludes `settings` (can mutate settings), `apps`, `build`, `auth-callback`, and `file:`.
    static let allowedAppLinkHosts: Set<String> = [
        "workspace", "pane", "tab", "session", "chief", "agent", "group",
    ]

    /// Local cmux control ports beyond Tag Opener (17320) that receive an explicit warning.
    static let localControlPorts: Set<Int> = [17321, 17322, 31415]

    /// True if `text` contains NUL, carriage return, tab, ESC, backspace, DEL, C0/C1 controls
    /// (except `\n` when `allowNewlines` is true), Unicode line/paragraph separators, BiDi
    /// controls, invisible filler characters (Hangul fillers / Braille blank), or Unicode Format
    /// (`\p{Cf}`) characters.
    static func containsForbiddenCharacters(_ text: String, allowNewlines: Bool) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0 || v == 0x0D || v == 0x1B || v == 0x08 || v == 0x7F { return true }
            if v < 0x20 {
                if allowNewlines && v == 0x0A { continue }
                return true
            }
            if (0x80...0x9F).contains(v) { return true }
            if v == 0x2028 || v == 0x2029 { return true }
            if v == 0x061C || (0x200E...0x200F).contains(v) || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v) {
                return true
            }
            // Invisible visual-spoofing fillers (Hangul fillers, Braille Pattern Blank) and non-ASCII spaces (Zs)
            if v == 0x115F || v == 0x1160 || v == 0x3164 || v == 0xFFA0 || v == 0x2800 { return true }
            if scalar.properties.generalCategory == .spaceSeparator && v != 0x20 { return true }
            if scalar.properties.generalCategory == .format { return true }
        }
        return false
    }

    static func validateCommand(_ raw: String) -> String? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              raw.utf8.count <= maximumCommandBytes,
              !containsForbiddenCharacters(raw, allowNewlines: true) else {
            return nil
        }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count <= maximumCommandLines else { return nil }
        var consecutiveBlank = 0
        for line in lines {
            // Reject wide runs of consecutive spaces that could push payload tails off-screen.
            var spaceRun = 0
            for ch in line {
                if ch == " " {
                    spaceRun += 1
                    if spaceRun > maximumConsecutiveSpaces { return nil }
                } else {
                    spaceRun = 0
                }
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                consecutiveBlank += 1
                if consecutiveBlank > maximumConsecutiveBlankLines { return nil }
            } else {
                consecutiveBlank = 0
            }
        }
        return raw
    }

    /// Resolves and constrains `cwd` to the chat's verified workspace roots (never arbitrary paths
    /// outside roots, never `/` or above `~`). Runs off the main actor.
    @concurrent static func validateCwd(
        _ raw: String?,
        allowedRoots: [String],
        fallback: String?,
        home: String?
    ) async -> String? {
        let canonicalHome = home.flatMap(AcpmuxPathPolicy.canonical)
        let isHomeOrAbovePath: (String) -> Bool = { path in
            (canonicalHome.map { AgentHome.isHomeOrAbove(path, home: $0) } ?? false)
                || AgentHome.isHomeOrAbove(path, home: home)
        }
        let canonicalRoots = allowedRoots.compactMap(AcpmuxPathPolicy.canonical).filter {
            AcpmuxPathPolicy.isDirectory($0) && !isHomeOrAbovePath($0)
        }
        if let raw {
            guard !raw.isEmpty, raw.utf8.count <= maximumCwdBytes,
                  !containsForbiddenCharacters(raw, allowNewlines: false),
                  let resolved = AcpmuxPathPolicy.canonical(raw),
                  AcpmuxPathPolicy.isDirectory(resolved),
                  !isHomeOrAbovePath(resolved),
                  canonicalRoots.contains(where: { AcpmuxPathPolicy.contains(root: $0, path: resolved) }) else {
                return nil
            }
            return resolved
        }
        if let fallback, let resolved = AcpmuxPathPolicy.canonical(fallback),
           AcpmuxPathPolicy.isDirectory(resolved),
           !isHomeOrAbovePath(resolved),
           canonicalRoots.contains(where: { AcpmuxPathPolicy.contains(root: $0, path: resolved) }) {
            return resolved
        }
        return canonicalRoots.first
    }

    /// Returns true if `label` looks like a numeric/hex/octal IPv4 component (including integer
    /// shorthand like `2130706433` or `0x7f000001`).
    private static func isNumericOrHexLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty else { return false }
        if label.hasPrefix("0x") {
            let hex = label.dropFirst(2)
            return !hex.isEmpty && hex.allSatisfy { $0.isHexDigit }
        }
        return label.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Returns true only for canonical dotted-quad IPv4 addresses without leading zeros (e.g.
    /// `127.0.0.1`), rejecting octal (`0177.0.0.1`), hex (`0x7f000001`), integer (`2130706433`),
    /// and short forms (`127.1`).
    private static func isCanonicalIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(part.count > 1 && part.first == "0"),
                  let octet = Int(part), (0...255).contains(octet) else {
                return false
            }
        }
        return true
    }

    /// True when `normalized` (lowercased, brackets & trailing dot stripped) is a non-canonical
    /// obfuscated IPv4 literal that must be rejected.
    static func isObfuscatedIPv4Host(_ normalized: String) -> Bool {
        guard !normalized.contains(":") else { return false }
        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty, labels.allSatisfy(isNumericOrHexLabel) else { return false }
        return !isCanonicalIPv4(normalized)
    }

    /// True when `normalized` (lowercased, brackets & trailing dot stripped) resolves to loopback
    /// or unspecified (`localhost`, `*.localhost`, `127.0.0.0/8`, `0.0.0.0`, `::1`, `::`,
    /// `::ffff:127.0.0.0/104`, `::ffff:0.0.0.0`).
    static func isLoopbackHost(_ normalized: String) -> Bool {
        if normalized == "localhost" || normalized.hasSuffix(".localhost") { return true }
        var addr4 = in_addr()
        if inet_pton(AF_INET, normalized, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            return (ip >> 24) == 127 || ip == 0
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, normalized, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: addr6) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isAllZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback6 = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMapped4 = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            let isMappedLoopbackOrZero = isMapped4 && (bytes[12] == 127 || bytes[12..<16].allSatisfy { $0 == 0 })
            return isAllZero || isLoopback6 || isMappedLoopbackOrZero
        }
        return false
    }

    /// Validates an `openUrl` target: only `http`/`https` (valid non-obfuscated host, no userinfo)
    /// or strictly read-only `cmux://` app links matching `linkScheme` or `"cmux"`.
    static func validateURL(_ raw: String, linkScheme: String?) -> AgentPaneRenderActionConfirmation? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumURLBytes,
              !containsForbiddenCharacters(trimmed, allowNewlines: false),
              let components = URLComponents(string: trimmed),
              let url = components.url,
              components.user == nil, components.password == nil,
              url.user == nil, url.password == nil,
              let scheme = components.scheme?.lowercased() else {
            return nil
        }
        if scheme == "http" || scheme == "https" {
            guard let rawHost = components.host, !rawHost.isEmpty,
                  let encodedHost = components.percentEncodedHost, !encodedHost.isEmpty else { return nil }
            // Reject percent-encoding in hosts (e.g. `127%2e0%2e0%2e1` or IPv6 zone IDs `%25en0`).
            let rawIsASCII = rawHost.unicodeScalars.allSatisfy(\.isASCII)
            if rawIsASCII && encodedHost.contains("%") { return nil }
            var normalized = encodedHost.lowercased()
            if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
                normalized = String(normalized.dropFirst().dropLast())
            }
            while normalized.hasSuffix(".") { normalized.removeLast() }
            guard !normalized.isEmpty, !isObfuscatedIPv4Host(normalized) else { return nil }

            let display = components.string ?? url.absoluteString
            let isLoopback = isLoopbackHost(normalized)
            var warnings: [String] = []
            if isLoopback && components.port == 17320 {
                let tag = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                warnings.append(tag.isEmpty
                    ? "Launches a local dev build on this Mac via Tag Opener."
                    : "Launches local dev build \"\(tag)\" on this Mac via Tag Opener.")
            } else if isLoopback, let port = components.port, localControlPorts.contains(port) {
                warnings.append("Connects to a local cmux service on port \(port) of this Mac.")
            } else if isLoopback {
                warnings.append("Opens a local address on this Mac.")
            }
            if !rawIsASCII {
                warnings.append("Domain contains non-ASCII characters (encoded host: \(encodedHost)).")
            }
            let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
            return .openUrl(url: url, displayURL: display, warning: warning, isAppLink: false)
        }
        let permittedSchemes = Set(["cmux"] + (linkScheme.map { [$0.lowercased()] } ?? []))
        if permittedSchemes.contains(scheme), scheme != AgentPaneSource.bundledScheme,
           components.port == nil,
           let host = components.host?.lowercased(), allowedAppLinkHosts.contains(host) {
            return .openUrl(url: url, displayURL: components.string ?? url.absoluteString, warning: nil, isAppLink: true)
        }
        return nil
    }

    /// Formats `command` for transparent display in the native confirmation dialog, putting
    /// scroll/truncation notices and line counts above the fold so payloads cannot be hidden.
    static func displayCommandLines(_ command: String) -> [String] {
        let split = command.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var lines: [String] = []
        if split.count > dialogScrollLineThreshold || command.count > dialogScrollCharThreshold {
            lines.append("Long command (\(split.count) lines, \(command.count) chars) — scroll to inspect all of it before clicking Run:")
        }
        if command.first?.isWhitespace == true || command.last?.isWhitespace == true {
            lines.append("(Contains leading or trailing whitespace)")
        }
        if split.count > 1 {
            lines.append("Command (\(split.count) lines):")
            lines.append(contentsOf: split.map { "  \($0)" })
        } else {
            lines.append("Command: \(command)")
        }
        return lines
    }
}

extension AgentPaneModel {
    /// Whether this pane currently represents a visible, local, writable owner chat on this Mac
    /// where a generative UI action may be confirmed and executed. Fails closed on missing hooks.
    func renderActionsAllowed(for requestedSessionId: String?) -> Bool {
        guard !chatIsElsewhere, !opensOnSubagent else { return false }
        guard onLocalPaths?() == true, gitWritesHere?() == true else { return false }
        if let shown = modalHost.isShownForModal, !shown() { return false }
        guard let current = sessionId, requestedSessionId == current else { return false }
        return true
    }

    /// Handles `renderAction.runCommand` and `renderAction.openUrl` from the first-party pane after
    /// an offline generative UI frame requested an action. Always enforces provenance, a real user
    /// click in this pane, single-in-flight dialog gating, strict input validation, native AppKit
    /// confirmation, and post-confirmation re-validation.
    func respondToRenderAction(_ action: AgentPaneRenderActionRequest) async -> [String: Any] {
        let requestedSessionId: String? = switch action {
        case .runCommand(_, _, let sessionId), .openUrl(_, let sessionId): sessionId
        }
        guard renderActionsAllowed(for: requestedSessionId) else {
            return AgentPaneReply.failure(code: "render_action.refused", message: "Generated UI actions are only available in local chats.")
        }
        guard !modalHost.renderActionInFlight else {
            return AgentPaneReply.failure(code: "render_action.busy", message: "Another generated UI action is awaiting confirmation.")
        }
        // Require a real click by the person inside this pane before presenting any native sheet,
        // preventing zero-click onload/setTimeout dialog spam from untrusted generated HTML.
        guard transport.gestures.consumeAnswerClick() else {
            return AgentPaneReply.failure(code: "render_action.gesture_required", message: "Click the control in the generated UI to run this action.")
        }
        modalHost.renderActionInFlight = true
        defer { modalHost.renderActionInFlight = false }

        switch action {
        case .runCommand(let rawCommand, let rawCwd, _):
            guard let command = AgentPaneRenderActionValidator.validateCommand(rawCommand) else {
                return AgentPaneReply.failure(code: "render_action.invalid", message: "Command contains unsupported or unsafe characters.")
            }
            let roots = fileOpenRoots()
            let fallback = terminalFolder ?? primaryRoot()
            let home = transport.homeFolder
            guard let resolvedCwd = await AgentPaneRenderActionValidator.validateCwd(
                rawCwd, allowedRoots: roots, fallback: fallback, home: home
            ) else {
                return AgentPaneReply.failure(code: "render_action.invalid_cwd", message: "Working directory is outside this chat's folders.")
            }
            guard renderActionsAllowed(for: requestedSessionId) else {
                return AgentPaneReply.failure(code: "render_action.refused", message: "Chat context changed.")
            }
            guard let confirm = modalHost.onConfirmRenderAction,
                  await confirm(.runCommand(command: command, cwd: resolvedCwd)) else {
                return AgentPaneReply.success(["executed": false])
            }
            // Re-verify provenance AND resolvedCwd after the native confirmation sheet (TOCTOU guard).
            guard renderActionsAllowed(for: requestedSessionId) else {
                return AgentPaneReply.failure(code: "render_action.refused", message: "Chat context changed.")
            }
            let revalidatedCwd = await AgentPaneRenderActionValidator.validateCwd(
                resolvedCwd, allowedRoots: fileOpenRoots(), fallback: nil, home: transport.homeFolder
            )
            guard revalidatedCwd == resolvedCwd else {
                return AgentPaneReply.failure(code: "render_action.invalid_cwd", message: "Working directory changed before execution.")
            }
            do {
                let id = try shell.run(command, cwd: resolvedCwd)
                return AgentPaneReply.success(["executed": true, "id": id, "command": command, "cwd": resolvedCwd])
            } catch {
                return AgentPaneReply.failure(code: "shell.failed", message: Self.shellFailureMessage(error))
            }

        case .openUrl(let rawURL, _):
            guard let confirmation = AgentPaneRenderActionValidator.validateURL(rawURL, linkScheme: linkScheme),
                  case .openUrl(let url, _, _, let isAppLink) = confirmation else {
                return AgentPaneReply.failure(code: "render_action.invalid", message: "Unsupported URL.")
            }
            guard let confirm = modalHost.onConfirmRenderAction, await confirm(confirmation) else {
                return AgentPaneReply.success(["opened": false])
            }
            guard renderActionsAllowed(for: requestedSessionId) else {
                return AgentPaneReply.failure(code: "render_action.refused", message: "Chat context changed.")
            }
            if isAppLink {
                let opened = modalHost.openRenderAppLink(url)
                return AgentPaneReply.success(["opened": opened])
            }
            guard let onOpenRenderURL = modalHost.onOpenRenderURL else {
                return AgentPaneReply.failure(code: "render_action.unavailable", message: "Cannot open URLs from this pane.")
            }
            onOpenRenderURL(url)
            return AgentPaneReply.success(["opened": true])
        }
    }
}
