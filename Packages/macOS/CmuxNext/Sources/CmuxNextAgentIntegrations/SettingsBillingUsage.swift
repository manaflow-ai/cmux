public import CmuxNextPages
public import CmuxNextSettings
public import Foundation
import CmuxNextCompat

/// Settings > Accounts > Billing & Settings > Cloud > Billing & Usage: the plan and this period's
/// usage meters, the bundled `cmux --json billing usage` answer passed through (cmux-tui
/// `cli/billing_usage.rs` reads `cloud.plan.get`, `cloud.usage.current` and `cloud.machine.list`
/// and works out every meter). This type only relays; it computes nothing, except that the plan's
/// name is the app's one product-name mapping (`planName`, the app passes `BillingStrings.planName`),
/// so the page says "cmux Pro" / "cmux NEXT Pro" as every other billing surface does.
///
/// `account_usage` rides along: the Cloud control plane's `GET /v1/account/usage` answer as it is.
/// Because that endpoint is optional and may respond slowly, once `cmux billing usage` returns we
/// bound the remaining wait by `usageTimeout` so a slow `/v1/account/usage` response cannot stall
/// Billing & Usage. Results are cached in memory per account key with in-flight request coalescing
/// and stale-while-revalidate so opening Settings > Cloud paints immediately.
@MainActor
public final class SettingsBillingUsage: PageProvider {
    public static let summaryOp = "cmux.settings.billing.summary"

    private let cli: @MainActor () async -> URL?
    private let planName: @MainActor (String) -> String?
    private let accountUsage: @MainActor () async -> JSONValue?
    private let runCLI: @concurrent @Sendable (URL, [String]) async throws -> (Int32, Data, Data)
    private let cacheKey: @MainActor () -> String?
    private let cacheTTL: TimeInterval
    private let staleTTL: TimeInterval
    private let usageTimeout: Duration

    private var cached: (key: String?, value: JSONValue, at: Date)?
    private var inFlight: (key: String?, task: Task<JSONValue, any Error>)?

    /// `planName`: a plan id's product name (nil: keep the CLI's). `accountUsage`: the control
    /// plane's account usage, nil when it could not be read. `runCLI` is the bundled CLI's runner
    /// (a fake in tests).
    public init(
        cli: @escaping @MainActor () async -> URL?,
        planName: @escaping @MainActor (String) -> String? = { _ in nil },
        accountUsage: @escaping @MainActor () async -> JSONValue? = SettingsBillingUsage.noAccountUsage,
        runCLI: @escaping @concurrent @Sendable (URL, [String]) async throws -> (Int32, Data, Data) = SettingsAgentIntegrations.run,
        cacheKey: @escaping @MainActor () -> String? = { nil },
        cacheTTL: TimeInterval = 60,
        staleTTL: TimeInterval = 600,
        usageTimeout: Duration = .seconds(3)
    ) {
        self.cli = cli
        self.planName = planName
        self.accountUsage = accountUsage
        self.runCLI = runCLI
        self.cacheKey = cacheKey
        self.cacheTTL = cacheTTL
        self.staleTTL = staleTTL
        self.usageTimeout = usageTimeout
    }

    /// `accountUsage`'s default: no control-plane usage. A named function, not an async closure
    /// literal, because Swift emits an async closure default in every calling module under one weak
    /// symbol (crash_ratchet.py async_closure_default_arg, cx-bsue).
    public static func noAccountUsage() async -> JSONValue? { nil }

    /// Starts a background read when the cache is cold or stale so Settings > Cloud answers at once.
    public func prewarm() {
        let key = cacheKey()
        if cached?.key != key { cached = nil }
        if let cached, Date().timeIntervalSince(cached.at) < cacheTTL { return }
        _ = startRefresh(for: key)
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.summaryOp else { throw PageError.unknownOp(op) }
        let key = cacheKey()
        if cached?.key != key { cached = nil }
        let forceFresh = params["fresh"]?.boolValue == true
        if !forceFresh, let cached {
            let age = Date().timeIntervalSince(cached.at)
            if age < cacheTTL {
                return cached.value
            }
            if age < staleTTL {
                _ = startRefresh(for: key)
                return cached.value
            }
        }
        return try await startRefresh(for: key).value
    }

    private func startRefresh(for key: String?) -> Task<JSONValue, any Error> {
        if let existing = inFlight, existing.key == key {
            return existing.task
        }
        let task = Task<JSONValue, any Error> { @MainActor [weak self] in
            guard let self else { throw Self.unavailable("billing usage unavailable") }
            defer {
                if self.inFlight?.key == key {
                    self.inFlight = nil
                }
            }
            let value = try await self.fetch()
            if self.cacheKey() == key {
                self.cached = (key: key, value: value, at: Date())
            }
            return value
        }
        inFlight = (key: key, task: task)
        return task
    }

    private func fetch() async throws -> JSONValue {
        guard let cli = await cli() else { throw Self.unavailable("no bundled cmux CLI") }
        let readUsage = accountUsage
        let usageTask = Task<JSONValue?, Never> { @MainActor in
            await readUsage()
        }
        let reply = try? await awaitConcurrently({ try await runCLI(cli, ["--json", "billing", "usage"]) })
        guard let reply, reply.0 == 0, let summary = SettingsIntegrationsHub.lastLine(reply.1),
              summary["plan_id"] != nil else {
            usageTask.cancel()
            let failure = reply.flatMap { SettingsIntegrationsHub.lastLine($0.1) ?? SettingsIntegrationsHub.lastLine($0.2) }
            throw PageError(code: failure?["error"]?["code"]?.stringValue ?? "cmux.page.unavailable",
                            message: failure?["error"]?["message"]?.stringValue ?? "billing usage did not answer")
        }
        let usage = await Self.bounded(usageTask, timeout: usageTimeout)
        return Self.with(accountUsage: usage, in: Self.named(summary, planName))
    }

    @MainActor
    private static func bounded(_ task: Task<JSONValue?, Never>, timeout: Duration) async -> JSONValue? {
        await withCheckedContinuation { continuation in
            var resumed = false
            let finish: @MainActor (JSONValue?) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            var deadlineTask: Task<Void, Never>?
            let readTask = Task {
                let value = await task.value
                deadlineTask?.cancel()
                finish(value)
            }
            deadlineTask = Task {
                // wakeup-allow: one-shot deadline on optional accountUsage call, cancelled when it answers
                do { try await ContinuousClock().sleep(for: timeout) } catch { return }
                task.cancel()
                readTask.cancel()
                finish(nil)
            }
        }
    }

    /// The summary with `account_usage` when the control plane answered one (an object); otherwise as it is.
    static func with(accountUsage usage: JSONValue?, in summary: JSONValue) -> JSONValue {
        guard case .object(var fields) = summary, let usage, usage.objectValue != nil else { return summary }
        fields["account_usage"] = usage
        return .object(fields)
    }

    /// The summary with `plan_name` from `planName` when the account has a plan.
    static func named(_ summary: JSONValue, _ planName: (String) -> String?) -> JSONValue {
        guard case .object(var fields) = summary, fields["has_plan"]?.boolValue == true,
              let id = fields["plan_id"]?.stringValue, let name = planName(id) else { return summary }
        fields["plan_name"] = .string(name)
        return .object(fields)
    }

    static func unavailable(_ why: String) -> PageError {
        PageError(code: "cmux.page.unavailable", message: why)
    }
}
