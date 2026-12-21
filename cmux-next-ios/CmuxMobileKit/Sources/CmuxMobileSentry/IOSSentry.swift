public import CmuxConnectivityTelemetry
public import CmuxSentryReporting
public import CmuxTelemetryUplink
import Foundation

/// Starts and stops Sentry in the iPhone app (crashes, app hangs, out-of-memory terminations;
/// cmux-next-ios/docs/OBSERVABILITY.md, "Sentry").
///
/// Sentry runs only when the build has a DSN (``IOSSentryBuild/dsn``) and ``IOSSentryPolicy`` allows it:
/// the app calls ``launch(_:)`` at start, and ``evaluate()`` whenever the answer can change, which is when
/// the signed-in account changes (the audience) and, in an App Store build, when the Send crash reports
/// choice does (``TelemetryPreference``). A change starts or stops the SDK at once
/// (`SentrySDK.close()`), with no relaunch.
///
/// A stop closes the SDK for this launch. A crash report an earlier launch left on disk is not deleted by it:
/// it is sent when Sentry next starts (a person who turns sharing off, then on again, sends it then).
///
/// Breadcrumbs: every record `ConnectivityTelemetry` keeps becomes one (``ConnectivityRecord/breadcrumb``), so a crash
/// shows the last link events.
@MainActor
public final class IOSSentry {
    /// The process's controller.
    public static let shared = IOSSentry()

    private let runtime: any MobileSentryRuntime
    private let audience: @Sendable () -> ConnectivityAudience
    private let appStoreCrashReports: @Sendable () -> Bool
    private let connectivity: ConnectivityTelemetry
    private let notificationCenter: NotificationCenter
    private var build: IOSSentryBuild?
    private var lastAudience: ConnectivityAudience?
    private var sinkInstalled = false
    private var defaultsObserver: (any NSObjectProtocol)?

    /// - Parameters:
    ///   - runtime: The SDK; a test passes a recording one so Sentry never starts.
    ///   - audience: The audience of the signed-in account (the connectivity recorder's).
    ///   - appStoreCrashReports: Whether an App Store build sends crash reports now.
    ///   - connectivity: The recorder whose records become breadcrumbs.
    ///   - notificationCenter: Where the Send crash reports choice's change is heard (`UserDefaults.didChangeNotification`).
    public init(
        runtime: any MobileSentryRuntime = LiveMobileSentryRuntime(),
        audience: @escaping @Sendable () -> ConnectivityAudience = { ConnectivityTelemetry.shared.audience },
        appStoreCrashReports: @escaping @Sendable () -> Bool = { TelemetryPreference.appStoreSendsCrashReports() },
        connectivity: ConnectivityTelemetry = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.runtime = runtime
        self.audience = audience
        self.appStoreCrashReports = appStoreCrashReports
        self.connectivity = connectivity
        self.notificationCenter = notificationCenter
    }

    /// Whether Sentry is running now.
    public var isRunning: Bool { runtime.isRunning }

    /// Takes the build's identity, hooks the connectivity records and (App Store only) the Send crash reports choice, and
    /// starts Sentry if it is allowed now. Call once, first thing at launch, on the main thread.
    /// - Returns: Whether Sentry is running.
    @discardableResult
    public func launch(_ build: IOSSentryBuild) -> Bool {
        self.build = build
        // Without a DSN there is nothing to start, nothing to listen to and no breadcrumb to keep.
        guard build.dsn != nil else { return false }
        installBreadcrumbSink()
        if build.config == .appStore, defaultsObserver == nil {
            defaultsObserver = notificationCenter.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.evaluate() }
            }
        }
        return evaluate()
    }

    /// Starts Sentry if the policy allows it and it is not running, stops it if not and it is, and keeps its
    /// audience tag (and breadcrumbs) right when the audience changed.
    /// - Returns: Whether Sentry is running.
    @discardableResult
    public func evaluate() -> Bool {
        guard let build, let options = build.options else { return false }
        let audience = audience()
        let previous = lastAudience
        lastAudience = audience
        let policy = IOSSentryPolicy(
            config: build.config,
            audience: audience,
            appStoreCrashReports: build.config == .appStore ? appStoreCrashReports() : false
        )
        if !policy.allowsSentry {
            if runtime.isRunning { runtime.stop() }
        } else if !runtime.isRunning {
            runtime.start(options, tags: ["cmux.config": build.config.rawValue, "cmux.audience": audience.rawValue])
        } else if previous != audience {
            // The team's records carry free-text detail: leaving the team forgets what they put on the trail.
            if previous == .team { runtime.clearBreadcrumbs() }
            runtime.setTag(audience.rawValue, for: "cmux.audience")
        }
        return runtime.isRunning
    }

    private func installBreadcrumbSink() {
        guard !sinkInstalled else { return }
        sinkInstalled = true
        // Runs on the recorder's drain task: the runtime is thread-safe and does nothing while stopped.
        connectivity.addSink { [runtime] record in
            guard runtime.isRunning, let breadcrumb = record.breadcrumb else { return }
            runtime.addBreadcrumb(breadcrumb)
        }
    }
}
