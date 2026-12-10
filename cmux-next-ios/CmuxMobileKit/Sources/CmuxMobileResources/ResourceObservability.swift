#if os(iOS)
import CmuxTelemetryUplink
import Foundation
import UIKit

/// The resources lane of the iPhone observability (docs/OBSERVABILITY.md, "Resources"), wired at
/// app start: the unclean-exit sentinel (`app_exit`), the MetricKit subscriber (`metrickit_daily`,
/// `app_exit`) and the foreground sampler (`resource_window`). Everything it sends goes through
/// `uplink.submit`.
@MainActor
public final class ResourceObservability {
    private let uplink: any TelemetrySubmitting
    private let identity: RunIdentity
    private let sentinel: LaunchSentinel
    private let sampler: ResourceSampler
    private let ingest: MetricKitIngest
    private var subscriber: MetricKitSubscriber?
    private var observers: [any NSObjectProtocol] = []
    private var started = false

    /// - Parameters:
    ///   - memoryWarnings: the count of memory warnings handled since launch (`MemoryPressure.shared.warnings`).
    ///   - includesDiskSpace: whether free disk space is sampled (off for App Store builds).
    ///   - stateDirectory: where the sentinel lives; the app's own Application Support folder by default.
    public init(
        memoryWarnings: @escaping @MainActor () -> Int,
        includesDiskSpace: Bool,
        uplink: any TelemetrySubmitting = TelemetryUplink.shared,
        stateDirectory: URL? = nil,
        bundle: Bundle = .main
    ) {
        let directory = stateDirectory ?? URL.applicationSupportDirectory.appendingPathComponent("cmux-diagnostics", isDirectory: true)
        let store = FileResourceStateStore(directory: directory)
        let probe = SystemResourceProbe(memoryWarnings: memoryWarnings, includesDiskSpace: includesDiskSpace)
        let sentinel = LaunchSentinel(store: store)
        self.uplink = uplink
        self.sentinel = sentinel
        ingest = MetricKitIngest(store: store, uplink: uplink)
        identity = RunIdentity(
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        sampler = ResourceSampler(
            probe: { probe.sample() },
            submit: { uplink.submit($0) },
            heartbeat: { foreground in sentinel.beat(now: Date(), foreground: foreground) }
        )
    }

    /// Call once, from the main thread, at app start.
    public func start() {
        guard !started else { return }
        started = true
        let application = UIApplication.shared
        // `.background` is a launch the person did not make (a push, a prewarm); anything else is to the screen.
        if let previous = sentinel.begin(identity: identity, now: Date(), foreground: application.applicationState != .background) {
            uplink.submit(previous.record(at: Date()))
        }
        let subscriber = MetricKitSubscriber(ingest: ingest)
        subscriber.start()
        self.subscriber = subscriber
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sampler.foregroundBegan() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sampler.backgroundBegan() }
            },
            center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Closing the window beats the sentinel as "background"; the end itself is where the app was.
                    let wasForeground = self.sampler.isSampling
                    self.sampler.backgroundBegan()
                    self.sentinel.willTerminate(now: Date(), foreground: wasForeground)
                }
            },
        ]
        if application.applicationState == .active { sampler.foregroundBegan() }
    }
}
#endif
