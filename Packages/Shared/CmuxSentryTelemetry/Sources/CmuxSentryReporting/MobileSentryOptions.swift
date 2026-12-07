public import CmuxSentryScrubbing
public import Sentry

/// The Sentry options of the iPhone app: crashes, app hangs, watchdog and out-of-memory terminations and
/// release health, and nothing else (cmux-next-ios/docs/OBSERVABILITY.md, "Sentry").
///
/// The terminal and the chat are end-to-end encrypted, so nothing that can capture the screen or the wire
/// is on: no screenshots, view hierarchy, session replay, tracing, network or UI breadcrumbs, user context
/// or logs. Every event and breadcrumb goes through ``MobileSentryEventGate`` (the shared scrubber, then a
/// deny-by-default allowlist).
public struct MobileSentryOptions: Sendable, Equatable {
    /// The Sentry project's DSN. Supplied by the build (Info.plist `CmuxSentryDSN`); never in the repository.
    public var dsn: String
    /// `cmux-ios@<version>+<build>`.
    public var release: String
    /// The build number.
    public var dist: String
    /// `dev`, `nightly` or `production`.
    public var environment: String

    /// - Parameters:
    ///   - dsn: The iOS project's DSN.
    ///   - release: The release name (``release(version:build:)``).
    ///   - dist: The build number.
    ///   - environment: The channel: `dev`, `nightly` or `production`.
    public init(dsn: String, release: String, dist: String, environment: String) {
        self.dsn = dsn
        self.release = release
        self.dist = dist
        self.environment = environment
    }

    /// `cmux-ios@<version>+<build>`, the name Sentry groups an app version's issues and sessions under.
    public static func release(version: String, build: String) -> String {
        "cmux-ios@\(version)+\(build)"
    }

    /// Applies the iPhone app's settings to `options`: what is on, and every capability that is off.
    ///
    /// Separate from ``makeOptions()`` so a test builds the options without starting the SDK.
    public func configure(_ options: Options) {
        options.dsn = dsn
        options.releaseName = release
        options.dist = dist
        options.environment = environment
        options.debug = false

        // On: the crash handler, app hangs, watchdog (out-of-memory) terminations, release health.
        options.enableCrashHandler = true
        options.enableAppHangTracking = true
        options.appHangTimeoutInterval = 2.0
        options.enableWatchdogTerminationTracking = true
        options.enableAutoSessionTracking = true
        options.attachStacktrace = true

        // Off: anything that can carry what the person sees or types.
        options.sendDefaultPii = false
        options.enableCaptureFailedRequests = false
        options.enableLogs = false
        options.enableMetrics = false
        // The Axiom lane's MetricKit subscriber owns the OS's reports; its crash and hang payloads are ignored there.
        options.enableMetricKit = false
        options.enableMetricKitRawPayload = false
        options.enableSpotlight = false
        options.enableMemoryIntrospection = false
        // No request URLs (they hold hosts, branches and paths) and no UI breadcrumbs (button titles, view names).
        options.enableNetworkBreadcrumbs = false
        options.enableAutoBreadcrumbTracking = false
        // Breadcrumbs are the connectivity records only (IOSSentry's sink): a few dozen are enough.
        options.maxBreadcrumbs = 50
        // No tracing: no transactions, spans, profiling, or the swizzles that feed them.
        options.tracesSampleRate = 0
        options.tracesSampler = nil
        options.enableAutoPerformanceTracing = false
        options.enableNetworkTracking = false
        options.enableFileIOTracing = false
        options.enableDataSwizzling = false
        options.enableFileManagerSwizzling = false
        options.enableCoreDataTracing = false
        options.enableGraphQLOperationTracking = false
        options.enablePersistingTracesWhenCrashing = false
        options.enableTimeToFullDisplayTracing = false
        options.enableSwizzling = false
        // The gate: scrubbing first, then everything not on the allowlist goes.
        let gate = MobileSentryEventGate()
        options.beforeSend = { event in gate.apply(event) }
        options.beforeBreadcrumb = { breadcrumb in gate.apply(breadcrumb) }
        options.beforeSendSpan = { span in SentryEventScrubber().scrub(span) }
        options.beforeSendLog = { _ in nil }
        #if os(iOS)
        options.attachScreenshot = false
        options.attachViewHierarchy = false
        options.enableUIViewControllerTracing = false
        options.enableUserInteractionTracing = false
        options.enablePreWarmedAppStartTracing = false
        options.reportAccessibilityIdentifier = false
        options.sessionReplay.sessionSampleRate = 0
        options.sessionReplay.onErrorSampleRate = 0
        #endif
    }

    /// A new `Options` with ``configure(_:)`` applied.
    public func makeOptions() -> Options {
        let options = Options()
        configure(options)
        return options
    }
}
