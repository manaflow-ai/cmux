import Foundation

/// Why a turn failed, in plain words, with the agent's own message kept as the detail.
///
/// Ports the Mac agent pane's `failureCopy.ts` (cx-w10a: `failureKind`, `failureCopy`), so a
/// failed turn reads the same on the phone, and adds the cmux model service's own refusals: a
/// harness on the `cmux` route that the hosted service turns away (403 "this team cannot use the
/// model router on this deployment yet") said that "API Error: 403 {json}" before.
public struct TurnFailureCopy: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case trustPending, trustUntrusted, noTeamAccount
        case modelServiceUnavailable, modelServiceNotConnected, modelServiceExpired, modelServiceUnreachable
        case rateLimited, unreachable, invalidKey, subscriptionLogin, proxyAuth, auth, modelUnavailable, other
    }

    public let kind: Kind
    /// The sentence the card shows.
    public let sentence: String
    /// The agent's raw message, when it says more than the sentence (under Details).
    public let detail: String?
    /// The sentence only says the turn failed: no kind matched, and the message had no words
    /// to show (none, or only a URL or a JSON body).
    public let isGeneric: Bool

    /// Why, in one short sentence (the sentence's first), for a one-line note such as the
    /// paused queue's; nil when the copy only says the turn failed.
    public var reason: String? {
        guard !isGeneric else { return nil }
        guard let end = sentence.range(of: ". ") else { return sentence }
        return String(sentence[..<end.lowerBound]) + "."
    }

    /// - Parameters:
    ///   - message: the turn's error text (`turn_result.errorText`, else `error`).
    ///   - harness: the harness profile id (`claude`, `cmux`, `claude-sr`, ...).
    ///   - harnessName: its display name, when known.
    public init(message: String?, harness: String? = nil, harnessName: String? = nil) {
        guard let raw = message?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            kind = .other
            sentence = String(localized: "mobile.agentChat.failure.ended", defaultValue: "The turn ended with an error.", bundle: .module)
            detail = nil
            isGeneric = true
            return
        }
        let parts = Self.apiError(raw)
        let kind = Self.kind(raw, parts: parts, harness: harness)
        let name = [harnessName, harness].compactMap { $0?.isEmpty == false ? $0 : nil }.first
            ?? String(localized: "mobile.agentChat.failure.theAgent", defaultValue: "The agent", bundle: .module)
        let status = Self.firstMatch(#"\b([45]\d\d)\b"#, in: raw)
        let via = Self.via(raw, harness: harness)
        // The JSON body's message as a sentence, else plain text as it is; never a URL or JSON.
        let otherText = parts.message.flatMap { Self.readable($0).map(Self.capitalized) } ?? Self.readable(raw)
        let addCommand = Self.firstMatch(Self.addCommand, in: raw) ?? "cr add"
        let route = via ?? String(localized: "mobile.agentChat.failure.theRoute", defaultValue: "The route", bundle: .module)
        let code = status ?? "401"
        let sentence: String = switch kind {
        case .trustPending: String(localized: "mobile.agentChat.failure.trustPending", defaultValue: "This folder isn't trusted for agents yet.", bundle: .module)
        case .trustUntrusted: String(localized: "mobile.agentChat.failure.trustUntrusted", defaultValue: "This folder isn't trusted, so the agent can't take prompts here.", bundle: .module)
        case .noTeamAccount:
            String(localized: "mobile.agentChat.failure.noTeamAccount", defaultValue: "\(name) needs a team account on this machine. To add one for the team, run \(addCommand) in this machine’s terminal.", bundle: .module)
        case .modelServiceUnavailable:
            (parts.message ?? raw).range(of: "this team", options: .caseInsensitive) != nil
                ? String(localized: "mobile.agentChat.failure.serviceUnavailableTeam", defaultValue: "cmux's model service isn't available for this team.", bundle: .module)
                : String(localized: "mobile.agentChat.failure.serviceUnavailable", defaultValue: "cmux's model service isn't available here.", bundle: .module)
        case .modelServiceNotConnected: String(localized: "mobile.agentChat.failure.serviceNotConnected", defaultValue: "cmux's model service isn't connected on the Mac. Open cmux on the Mac, then try again.", bundle: .module)
        case .modelServiceExpired: String(localized: "mobile.agentChat.failure.serviceExpired", defaultValue: "cmux's model service sign-in expired on the Mac. Open cmux on the Mac to renew it.", bundle: .module)
        case .modelServiceUnreachable: String(localized: "mobile.agentChat.failure.serviceUnreachable", defaultValue: "Can't reach cmux's model service right now. Try again in a moment.", bundle: .module)
        case .rateLimited: String(localized: "mobile.agentChat.failure.rateLimited", defaultValue: "\(name) is rate limited or out of capacity. Try again in a moment, or switch model.", bundle: .module)
        case .unreachable: via.map { host in String(localized: "mobile.agentChat.failure.unreachableVia", defaultValue: "\(name) could not reach \(host).", bundle: .module) }
            ?? String(localized: "mobile.agentChat.failure.unreachable", defaultValue: "\(name) could not reach its server.", bundle: .module)
        case .invalidKey: String(localized: "mobile.agentChat.failure.invalidKey", defaultValue: "\(name) has no valid API key. Check the key its profile uses.", bundle: .module)
        case .proxyAuth: String(localized: "mobile.agentChat.failure.proxyAuth", defaultValue: "\(route) refused \(name)’s request (\(code)). Check that route’s key or account.", bundle: .module)
        case .subscriptionLogin: String(localized: "mobile.agentChat.failure.subscriptionLogin", defaultValue: "\(name) is signed out or its sign-in expired.", bundle: .module)
        case .auth: String(localized: "mobile.agentChat.failure.auth", defaultValue: "The provider refused \(name)’s credentials (\(code)).", bundle: .module)
        case .modelUnavailable: String(localized: "mobile.agentChat.failure.modelUnavailable", defaultValue: "\(name) can't use this model with the Mac's account. Pick another model.", bundle: .module)
        case .other: otherText ?? String(localized: "mobile.agentChat.failure.other", defaultValue: "\(name) stopped with an error.", bundle: .module)
        }
        self.kind = kind
        self.sentence = sentence
        isGeneric = kind == .other && otherText == nil
        detail = sentence == raw ? nil : raw
    }

    /// The copy for a failed turn's card, kept by what it is made from: a row's body runs again
    /// with every change of its chat (a streamed token of a later turn), and making the copy runs
    /// about 15 regular expressions over the message (2.3 to 2.7% of a core while a chat streamed
    /// under a failed turn's card, Time Profiler, 2026-12-08).
    @MainActor public static func cached(message: String?, harness: String? = nil, harnessName: String? = nil) -> TurnFailureCopy {
        let key = CacheKey(message: message, harness: harness, harnessName: harnessName)
        if let copy = cache[key] { return copy }
        let copy = TurnFailureCopy(message: message, harness: harness, harnessName: harnessName)
        // A chat's failed turns on screen are a handful; the bound is for a long session's worth.
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        cache[key] = copy
        return copy
    }

    private struct CacheKey: Hashable {
        var message: String?
        var harness: String?
        var harnessName: String?
    }

    @MainActor private static var cache: [CacheKey: TurnFailureCopy] = [:]

    /// `message` for a toast or a refusal line: a JSON error body becomes its sentence;
    /// plain text stays as it is.
    public static func plain(_ message: String, harness: String? = nil, harnessName: String? = nil) -> String {
        plainIfSaid(message, harness: harness, harnessName: harnessName) ?? TurnFailureCopy(message: message, harness: harness, harnessName: harnessName).sentence
    }

    /// `plain`, or nil when a JSON body says nothing a person can read: a refusal is not a turn that
    /// stopped, so its caller falls through to its own line ("Your Mac couldn't do that.").
    public static func plainIfSaid(_ message: String, harness: String? = nil, harnessName: String? = nil) -> String? {
        guard message.contains("{"), message.contains("}") else { return message }
        let copy = TurnFailureCopy(message: message, harness: harness, harnessName: harnessName)
        return copy.isGeneric ? nil : copy.sentence
    }

    // MARK: - Classification (the Mac's order: trust, capacity and network first)

    static func kind(_ raw: String, parts: (code: String?, message: String?), harness: String?) -> Kind {
        if raw.range(of: #"\btrust\.pending\b"#, options: [.regularExpression, .caseInsensitive]) != nil { return .trustPending }
        if raw.range(of: #"\btrust\.untrusted\b"#, options: [.regularExpression, .caseInsensitive]) != nil { return .trustUntrusted }
        // CodeRouter's refusal on a team Cloud machine with no team account for the agent (a 403
        // `no_account_configured`, web/services/coderouter/noAccountMessage.ts). Codex shows only its
        // `error.message`, so the fixed opening is the signal. Before capacity and sign-in: a team
        // machine refuses own sign-ins, and no retry or model switch helps.
        if matches(Self.noTeamAccount, raw), firstMatch(Self.addCommand, in: raw) != nil { return .noTeamAccount }
        // The cmux model service and its local relay say what is wrong in their own codes.
        switch parts.code {
        case "router.no_upstream": return .modelServiceNotConnected
        case "router.upstream_expired": return .modelServiceExpired
        case "router.unreachable": return .modelServiceUnreachable
        default: break
        }
        let routerRefusal = raw.range(of: "model router", options: .caseInsensitive) != nil
            || (harness == "cmux" && (parts.code ?? "").hasPrefix("auth."))
        if routerRefusal, parts.code == "auth.forbidden" || raw.range(of: #"\b403\b"#, options: .regularExpression) != nil {
            return .modelServiceUnavailable
        }
        // The account can't run the chat's model (Codex with a ChatGPT account, a retired model).
        if matches(Self.rate, raw) { return .rateLimited }
        if matches(Self.modelUnavailable, parts.message ?? raw) { return .modelUnavailable }
        if matches(Self.unreachable, raw) { return .unreachable }
        // Codex's dropped stream ("stream disconnected before completion: …") prefixes any server
        // failure, so it is the network only when no sign-in or full context is named after it
        // (the Mac's DROPPED rule, failureCopy.ts): those keep their own sentence.
        let signIn = [Self.invalidKey, Self.subscription, Self.auth].contains { matches($0, raw) }
        if matches(Self.dropped, raw), !signIn, !matches(Self.contextFull, raw) { return .unreachable }
        let via = via(raw, harness: harness)
        if matches(Self.invalidKey, raw), !(matches(Self.subscription, raw) && via == nil) { return .invalidKey }
        if matches(Self.auth, raw), via != nil { return .proxyAuth }
        if matches(Self.subscription, raw) { return .subscriptionLogin }
        if matches(Self.auth, raw) { return .auth }
        return .other
    }

    /// `API Error: 403 {"error":{"code":…,"message":…}}` (Claude Code), or a bare JSON error body:
    /// the inner code and message. Both the cmux shape (`error.code`) and the Messages API shape
    /// (`error.type`) are read.
    static func apiError(_ raw: String) -> (code: String?, message: String?) {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
              let data = String(raw[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        let error = object["error"] as? [String: Any] ?? object
        let message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = (error["code"] as? String) ?? (error["type"] as? String)
        return (code, message?.isEmpty == false ? message : nil)
    }

    /// The current server's opening, and the one before it.
    private static let noTeamAccount = #"needs a team account on this machine|account is shared with this Cloud machine's team"#
    /// The command the refusal names, captured.
    private static let addCommand = #"\b(cr add (?:codex|claude|opencode))\b"#
    private static let modelUnavailable = #"\bmodel\b.{0,80}\b(?:is not supported|isn't supported|not supported|does not exist|is not available|not available|not found|unknown model|no access)|(?:unknown|unsupported|invalid) model"#
    private static let rate = #"\b(?:429|529)\b|rate.?limit|too many requests|overloaded|at capacity|no non-exhausted|usage limit|quota|\b503\b|service unavailable"#
    /// Network failures.
    private static let unreachable = #"ECONNREFUSED|ENOTFOUND|ETIMEDOUT|EAI_AGAIN|ECONNRESET|EHOSTUNREACH|fetch failed|socket hang up|connection (?:refused|reset|closed|error)|could not (?:connect|resolve)|network (?:error|is unreachable)|\bunreachable\b|timed out|error decoding response body|unexpected (?:eof|end of (?:file|stream))"#
    /// A dropped stream: Codex's Rust client's "stream disconnected before completion: error sending
    /// request for url (…)" (I35 audit), the Mac's DROPPED words.
    private static let dropped = #"stream disconnected|error sending request|connection (?:aborted|lost)|upstream connect error|premature close|other side closed|gateway timeout"#
    /// The conversation outgrew the model's context window (the Mac's CONTEXT_FULL).
    private static let contextFull = #"prompt is too long|input is too long|context[ _-]?length[ _-]?exceeded|maximum context length|exceeds? (?:the )?(?:model's )?(?:maximum )?context(?: window| length| limit)?|context (?:window|limit) (?:is )?(?:full|exceeded)"#
    private static let invalidKey = #"invalid[ _-]?(?:x-)?api[ _-]?key|incorrect api key|api key (?:is )?(?:missing|not set|not found|invalid)|no api key|(?:ANTHROPIC|OPENAI)_API_KEY"#
    private static let subscription = #"not logged in|login required|please (?:run )?/login|(?:claude|codex) (?:auth )?login|oauth token (?:has )?expired|session (?:has )?expired|refresh token|invalid_grant|sign(?:ed)? ?in again"#
    private static let auth = #"\b40[13]\b|unauthori[sz]ed|forbidden|authenticat|\boauth\b"#
    /// Profiles that reach their provider through a proxy acpmux knows by name (the Mac's list).
    private static let proxyProfiles = ["claude-sr": "subrouter", "claude-cr": "CodeRouter"]
    private static let providerHosts = #"(?:^|\.)(?:anthropic\.com|openai\.com|chatgpt\.com|claude\.ai)(?::\d+)?$"#

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    /// The proxy or endpoint a failure names: a host that is not the provider's, else the profile's known proxy.
    static func via(_ raw: String, harness: String?) -> String? {
        if let host = firstMatch(#"https?://([^\s/'")\]]+)"#, in: raw),
           host.range(of: providerHosts, options: [.regularExpression, .caseInsensitive]) == nil {
            return host
        }
        return harness.flatMap { proxyProfiles[$0] }
    }

    /// `text` when it reads as words: nil when it carries a URL or a JSON body, which the card
    /// never shows as its sentence (the raw text stays under Details).
    static func readable(_ text: String) -> String? {
        if text.range(of: #"[a-z][a-z0-9+.-]*://"#, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        if text.range(of: #"[{\[]\s*""#, options: .regularExpression) != nil, text.contains("}") || text.contains("]") { return nil }
        return text
    }

    private static func capitalized(_ text: String) -> String {
        guard let first = text.first else { return text }
        let sentence = first.uppercased() + text.dropFirst()
        return sentence.hasSuffix(".") || sentence.hasSuffix("!") || sentence.hasSuffix("?") ? sentence : sentence + "."
    }
}
