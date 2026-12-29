public import CmuxNextPageContract
public import Foundation
public import Observation
import CmuxNextCompat

/// Settings > Developer: cmux API tokens (cmux platform `/v1/tokens`), from the bundled
/// `cmux token list --json` (and `cmux token github list --json` for a person who may manage the
/// team's). New Token, Revoke, Allow Repository and Remove run `cmux token ...`, only on the
/// person's click. The CLI owns every request, the bearer, the team and every refusal (cmux-tui
/// `cli/api_tokens.rs`): this type only relays.
///
/// A new token is the one secret here: `create` answers it to the page that clicked, once, and
/// this type keeps no copy (never in `state`, a log or the next answer), so only that page holds it
/// until the person's Done.
///
/// Leo, 2026-11-25: "Should we be offering tokens/api keys for people to be accessing our stuff
/// with?" and "Convienient beats all. Just make good ui for it so people flow."
@MainActor
@Observable
public final class SettingsDeveloperTokens: PageProvider {
    private nonisolated static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Fast UTF-8 validation matching `^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$`.
    nonisolated static func isValidRepository(_ repository: String) -> Bool {
        var ownerLen = 0
        var repoLen = 0
        var sawSlash = false
        for byte in repository.utf8 {
            if !sawSlash {
                if byte == 0x2F {
                    guard ownerLen >= 1 && ownerLen <= 39 else { return false }
                    sawSlash = true
                } else if ownerLen == 0 {
                    guard (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                        || (byte >= 0x61 && byte <= 0x7A) else { return false }
                    ownerLen = 1
                } else {
                    guard ownerLen < 39,
                          (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                          || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D else { return false }
                    ownerLen += 1
                }
            } else {
                guard repoLen < 100,
                      (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                      || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2E || byte == 0x5F || byte == 0x2D else { return false }
                repoLen += 1
            }
        }
        return sawSlash && repoLen >= 1
    }

    /// Formats a positive finite USD spend cap to two decimal places when exact at 0.01 precision.
    nonisolated static func formatSpendCap(_ cap: Double) -> String? {
        guard cap > 0, cap.isFinite else { return nil }
        if cap < 9e13 {
            let cents = (cap * 100.0).rounded()
            guard cents >= 0, cents < 9e15 else { return nil }
            let totalCents = UInt64(cents)
            let dollars = totalCents / 100
            let rem = UInt8(truncatingIfNeeded: totalCents % 100)
            var out: [UInt8] = []
            out.reserveCapacity(24)
            if dollars == 0 {
                out.append(0x30)
            } else {
                var current = dollars
                while current > 0 {
                    out.append(UInt8(truncatingIfNeeded: current % 10) &+ 48)
                    current /= 10
                }
                out.reverse()
            }
            out.append(0x2E)
            out.append(48 &+ (rem / 10))
            out.append(48 &+ (rem % 10))
            let formatted = String(decoding: out, as: UTF8.self)
            return Double(formatted) == cap ? formatted : nil
        }
        let formatted = String(format: "%.2f", locale: Self.posixLocale, cap)
        return Double(formatted) == cap ? formatted : nil
    }

    private nonisolated static func containsListed(_ value: JSONValue, _ key: String, id: String) -> Bool {
        guard let items = value[key]?.arrayValue else { return false }
        for item in items where item["id"]?.stringValue == id { return true }
        return false
    }
    public static let stateOp = "cmux.settings.tokens.state"
    public static let runOp = "cmux.settings.tokens.run"

    /// The CLI's list, as it printed it (webviews/src/pages/settings/ops.ts `DeveloperTokensState`).
    private(set) var list: JSONValue = .null
    private(set) var githubRules: JSONValue = .null
    private(set) var loading = false
    /// `unavailable` (no bundled cmux CLI) or `failed` (the list did not answer).
    private(set) var problem: String?
    /// The last action's refusal, in the CLI's words.
    private(set) var lastError: (action: String, code: String, message: String)?

    @ObservationIgnored private let cli: @MainActor () async -> URL?
    @ObservationIgnored private let runCLI: @concurrent @Sendable (URL, [String], Data?) async throws -> (Int32, Data, Data)
    @ObservationIgnored private var generation = 0

    public init(cli: @escaping @MainActor () async -> URL?,
                runCLI: @escaping @concurrent @Sendable (URL, [String], Data?) async throws -> (Int32, Data, Data) = SettingsIntegrationsHub.run) {
        self.cli = cli
        self.runCLI = runCLI
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.stateOp: return state
        case Self.runOp: return try await run(params, context: context)
        default: throw PageError.unknownOp(op)
        }
    }

    /// The page's `cmux.settings.tokens.state`.
    var state: JSONValue {
        let canManage = list["canManageTeamTokens"]?.boolValue == true
        return [
            "loading": .bool(loading),
            "problem": problem.map(JSONValue.string) ?? .null,
            "listError": problem == "failed" ? (list["error"] ?? .null) : .null,
            "platform": list["platform"] ?? .null,
            "team": list["team"] ?? .null,
            "tokens": list["tokens"] ?? .array([]),
            "canManageTeamTokens": .bool(canManage),
            "githubRules": canManage ? (githubRules["rules"] ?? .null) : .null,
            "error": lastError.map { ["action": .string($0.action), "code": .string($0.code), "message": .string($0.message)] } ?? .null,
        ]
    }

    /// One gesture: `refresh`; `create` with a new token's fields; `revoke` with a listed token `id`;
    /// `allowRepository` with a rule's fields; `removeRepository` with a listed rule `id`. Only
    /// refresh runs without the person's click.
    func run(_ params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        let action = params["action"]?.stringValue ?? ""
        if action == "refresh" {
            await refresh()
            return .object([:])
        }
        guard context.userGesture || context.isConfirmedUser else {
            throw PageError(code: PageNativeOp.userOnlyCode, message: "\(action) needs a click in the page")
        }
        let words = try Self.arguments(action: action, params: params, list: list, rules: githubRules)
        guard let cli = await cli() else { throw PageError(code: "cmux.page.unavailable", message: "no bundled cmux CLI") }
        let reply = try? await awaitConcurrently({ try await runCLI(cli, ["token"] + words + ["--json"], nil) })
        let answer = reply.flatMap { SettingsIntegrationsHub.lastLine($0.1) }
        var created: JSONValue = .null
        let actionSucceeded: Bool
        if let answer, answer["ok"]?.boolValue == true {
            if action == "create", let token = answer["token"]?.stringValue, !token.isEmpty {
                created = ["token": .string(token), "tokenInfo": answer["tokenInfo"] ?? .null]
                lastError = nil
                actionSucceeded = true
            } else if action == "create" {
                lastError = (action, "cli.invalid", "create did not return a token")
                actionSucceeded = false
            } else {
                lastError = nil
                actionSucceeded = true
            }
        } else {
            lastError = (action,
                         answer?["error"]?["code"]?.stringValue ?? "cli.failed",
                         answer?["error"]?["message"]?.stringValue ?? "")
            actionSucceeded = false
        }
        await refresh()
        return created == .null ? ["ok": .bool(actionSucceeded)] : ["ok": .bool(actionSucceeded), "created": created]
    }

    /// The ids the list named under `key` of `value`.
    nonisolated static func listed(_ value: JSONValue, _ key: String) -> Set<String> {
        Set((value[key]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
    }

    /// The scopes a gesture names, each one of the three, at least one.
    nonisolated static func scopes(_ params: JSONValue) throws -> [String] {
        var mask: UInt8 = 0
        for item in params["scopes"]?.arrayValue ?? [] {
            guard let name = item.stringValue else { continue }
            switch name {
            case "machines": mask |= 1 << 0
            case "chats": mask |= 1 << 1
            case "usage": mask |= 1 << 2
            default:
                throw PageError.invalidParams("scopes are machines, chats or usage, at least one")
            }
        }
        guard mask != 0 else {
            throw PageError.invalidParams("scopes are machines, chats or usage, at least one")
        }
        var result: [String] = []
        result.reserveCapacity(3)
        if (mask & (1 << 0)) != 0 { result.append("machines") }
        if (mask & (1 << 1)) != 0 { result.append("chats") }
        if (mask & (1 << 2)) != 0 { result.append("usage") }
        return result
    }

    /// A free-text value as one `--flag=value` word: trimmed, one line, at most `limit` characters.
    nonisolated static func text(_ params: JSONValue, _ key: String, limit: Int) -> String? {
        guard let raw = params[key]?.stringValue else { return nil }
        var fastResult: String?? = nil
        raw.utf8.withContiguousStorageIfAvailable { buf in
            let count = buf.count
            var start = 0
            while start < count {
                let byte = buf[start]
                if byte >= 0x80 { fastResult = nil; return }
                if !(byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)) { break }
                start += 1
            }
            if start == count { fastResult = .some(nil); return }
            var end = count - 1
            while end > start {
                let byte = buf[end]
                if byte >= 0x80 { fastResult = nil; return }
                if !(byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)) { break }
                end -= 1
            }
            let len = end - start + 1
            for index in start...end {
                let byte = buf[index]
                if byte >= 0x80 { fastResult = nil; return }
                if byte >= 0x0A && byte <= 0x0D { fastResult = .some(nil); return }
            }
            guard len <= limit else { fastResult = .some(nil); return }
            if start == 0 && len == count {
                fastResult = .some(raw)
            } else {
                fastResult = .some(String(decoding: buf[start...end], as: UTF8.self))
            }
        }
        if let resolved = fastResult { return resolved }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= limit, !value.contains(where: \.isNewline) else { return nil }
        return value
    }

    /// The CLI words (after `token`) for one action. Every id is one the page was shown, and every
    /// value goes as `--flag=value`, so a page script cannot pass flags of its own.
    nonisolated static func arguments(action: String, params: JSONValue, list: JSONValue, rules: JSONValue) throws -> [String] {
        let id = params["id"]?.stringValue ?? ""
        switch action {
        case "create":
            guard let name = text(params, "name", limit: 64) else { throw PageError.invalidParams("name is 1 to 64 characters") }
            var words = ["create", "--name=\(name)"]
            words += try scopes(params).map { "--scope=\($0)" }
            switch params["expiresInDays"] {
            case .some(.null): words.append("--expires-days=never")
            case let value?:
                guard let days = value.doubleValue, days >= 1, days <= 365, days == days.rounded() else {
                    throw PageError.invalidParams("expiresInDays is 1 to 365, or null")
                }
                words.append("--expires-days=\(Int(days))")
            case nil: break
            }
            if let rawCap = params["spendCapUsd"], !rawCap.isNull {
                guard let cap = rawCap.doubleValue, let formatted = Self.formatSpendCap(cap) else {
                    throw PageError.invalidParams("spendCapUsd is a positive amount with at most two decimal places")
                }
                words.append("--spend-cap=" + formatted)
            }
            let owner = params["owner"]?.stringValue ?? "me"
            guard owner == "me" || (owner == "team" && list["canManageTeamTokens"]?.boolValue == true) else {
                throw PageError.invalidParams("owner is me, or team for a team admin")
            }
            words.append("--owner=\(owner)")
            return words
        case "revoke":
            guard containsListed(list, "tokens", id: id) else { throw PageError.invalidParams("id must be a listed token") }
            return ["revoke", id]
        case "allowRepository":
            guard list["canManageTeamTokens"]?.boolValue == true else { throw PageError.invalidParams("only a team admin allows a repository") }
            guard let repository = text(params, "repository", limit: 140), Self.isValidRepository(repository) else {
                throw PageError.invalidParams("repository is owner/name")
            }
            var words = ["github", "allow", "--repository=\(repository)"]
            for key in ["ref", "environment"] {
                guard let value = params[key], !value.isNull else { continue }
                guard let raw = value.stringValue else { throw PageError.invalidParams("\(key) must be text") }
                if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                guard let filter = text(params, key, limit: 255) else {
                    throw PageError.invalidParams("\(key) must be one line, at most 255 characters")
                }
                words.append("--\(key)=\(filter)")
            }
            words += try scopes(params).map { "--scope=\($0)" }
            return words
        case "removeRepository":
            guard containsListed(rules, "rules", id: id) else { throw PageError.invalidParams("id must be a listed repository") }
            return ["github", "remove", id]
        default:
            throw PageError.invalidParams("unknown action \(action)")
        }
    }

    /// Reads the list again (and the GitHub rules for a team admin); only the newest read writes it.
    public func refresh() async {
        generation += 1
        let mine = generation
        loading = true
        let locatedCLI = await cli()
        guard mine == generation else { return }
        guard let cli = locatedCLI else {
            list = .null
            githubRules = .null
            loading = false
            problem = "unavailable"
            return
        }
        let reply = try? await awaitConcurrently({ try await runCLI(cli, ["token", "list", "--json"], nil) })
        guard mine == generation else { return }
        guard let reply, let value = SettingsIntegrationsHub.lastLine(reply.1) else {
            loading = false
            problem = "failed"
            return
        }
        list = value
        problem = value["ok"]?.boolValue == true ? nil : "failed"
        if problem == nil, value["canManageTeamTokens"]?.boolValue == true {
            let rules = try? await awaitConcurrently({ try await runCLI(cli, ["token", "github", "list", "--json"], nil) })
            guard mine == generation else { return }
            let read = rules.flatMap { SettingsIntegrationsHub.lastLine($0.1) }
            githubRules = read?["ok"]?.boolValue == true ? (read ?? .null) : .null
        } else {
            githubRules = .null
        }
        loading = false
    }
}
