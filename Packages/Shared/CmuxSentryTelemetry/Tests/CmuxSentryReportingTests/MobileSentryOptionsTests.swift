import Sentry
import Testing

@testable import CmuxSentryReporting

/// The iPhone app's Sentry options, asserted on the `Options` object itself: nothing here starts the SDK.
@Suite struct MobileSentryOptionsTests {
    private let settings = MobileSentryOptions(
        dsn: "https://publickey@o1.ingest.sentry.io/2",
        release: MobileSentryOptions.release(version: "1.2.0", build: "450"),
        dist: "450",
        environment: "nightly"
    )

    @Test func releaseIsNamedByVersionAndBuild() {
        #expect(MobileSentryOptions.release(version: "1.2.0", build: "450") == "cmux-ios@1.2.0+450")
        let options = settings.makeOptions()
        #expect(options.releaseName == "cmux-ios@1.2.0+450")
        #expect(options.dist == "450")
        #expect(options.environment == "nightly")
        #expect(options.dsn == "https://publickey@o1.ingest.sentry.io/2")
    }

    @Test func crashesHangsOutOfMemoryAndReleaseHealthAreOn() {
        let options = settings.makeOptions()
        #expect(options.enableCrashHandler)
        #expect(options.enableAppHangTracking)
        #expect(options.appHangTimeoutInterval == 2.0)
        #expect(options.enableWatchdogTerminationTracking)
        #expect(options.enableAutoSessionTracking)
        #expect(options.attachStacktrace)
    }

    @Test func everythingThatCouldCaptureTheScreenOrTheWireIsOff() {
        let options = settings.makeOptions()
        #expect(options.sendDefaultPii == false)
        #expect(options.enableCaptureFailedRequests == false)
        #expect(options.enableLogs == false)
        #expect(options.enableMetrics == false)
        #expect(options.enableMetricKit == false)
        #expect(options.enableMetricKitRawPayload == false)
        #expect(options.enableSpotlight == false)
        #expect(options.enableMemoryIntrospection == false)
        #expect(options.enableNetworkBreadcrumbs == false)
        #expect(options.enableAutoBreadcrumbTracking == false)
        #expect(options.enableNetworkTracking == false)
        #expect(options.enableFileIOTracing == false)
        #expect(options.enableDataSwizzling == false)
        #expect(options.enableFileManagerSwizzling == false)
        #expect(options.enableCoreDataTracing == false)
        #expect(options.enableGraphQLOperationTracking == false)
        #expect(options.enableAutoPerformanceTracing == false)
        #expect(options.enableTimeToFullDisplayTracing == false)
        #expect(options.enablePersistingTracesWhenCrashing == false)
        #expect(options.enableSwizzling == false)
        #expect(options.tracesSampleRate == 0)
        #expect(options.tracesSampler == nil)
        #expect(options.isTracingEnabled == false)
        #expect(options.maxBreadcrumbs == 50)
        #expect(options.debug == false)
    }

    #if os(iOS)
    @Test func screenshotsViewHierarchyReplayAndUITracingAreOff() {
        let options = settings.makeOptions()
        #expect(options.attachScreenshot == false)
        #expect(options.attachViewHierarchy == false)
        #expect(options.enableUIViewControllerTracing == false)
        #expect(options.enableUserInteractionTracing == false)
        #expect(options.enablePreWarmedAppStartTracing == false)
        #expect(options.reportAccessibilityIdentifier == false)
        #expect(options.sessionReplay.sessionSampleRate == 0)
        #expect(options.sessionReplay.onErrorSampleRate == 0)
    }
    #endif

    @Test func theGateIsInstalledOnEveryOutgoingPath() {
        let options = settings.makeOptions()
        #expect(options.beforeSend != nil)
        #expect(options.beforeBreadcrumb != nil)
        #expect(options.beforeSendSpan != nil)
        // Structured logs are dropped outright, whatever turns them on later.
        #expect(options.beforeSendLog != nil)
    }

    @Test func theInstalledBeforeSendIsTheGate() throws {
        let options = settings.makeOptions()
        let event = Event()
        event.message = SentryMessage(formatted: "$ cat ~/.ssh/id_ed25519")
        let sent = try #require(options.beforeSend?(event))
        #expect(sent.message == nil)
    }

    @Test func foreignBreadcrumbsAreDroppedByTheInstalledCallback() {
        let options = settings.makeOptions()
        let tap = Breadcrumb(level: .info, category: "ui.click")
        tap.message = "Delete workspace Payroll"
        #expect(options.beforeBreadcrumb?(tap) == nil)
        let ours = Breadcrumb(level: .info, category: MobileSentryEventGate.breadcrumbCategory)
        ours.message = "link.dial_failed failure"
        #expect(options.beforeBreadcrumb?(ours) != nil)
    }
}
