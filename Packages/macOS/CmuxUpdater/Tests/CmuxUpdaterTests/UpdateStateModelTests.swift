import Foundation
import Testing
@preconcurrency import Sparkle
@testable import CmuxUpdater

@MainActor
@Suite struct UpdateStateModelTests {
    private func makeItem(_ version: String) -> SUAppcastItem {
        SUAppcastItem(dictionary: [
            "title": "cmux \(version)",
            "pubDate": "Wed, 25 Mar 2026 12:00:00 +0000",
            "enclosure": [
                "url": "https://example.com/cmux.zip",
                "length": "1024",
                "sparkle:version": version,
                "sparkle:shortVersionString": version,
            ],
        ]) ?? SUAppcastItem.empty()
    }

    /// Regression for #8368: `updaterDidNotFindUpdate` is shared by background probes and
    /// foreground checks. Clearing passive detection must never answer or remove an unrelated
    /// foreground prompt.
    @Test func clearingDetectedUpdateDoesNotDismissForegroundPrompt() {
        let model = UpdateStateModel()
        let detected = makeItem("0.64.15")
        let foreground = makeItem("0.64.16")
        let reply = ChoiceBox()
        let driver = UpdateDriver(
            model: model,
            log: NoopUpdateLog(),
            clock: SystemUpdateClock(),
            isDevLikeBundle: false
        )

        model.recordDetectedUpdate(detected)
        model.setState(.updateAvailable(.init(appcastItem: foreground, reply: { choice in
            MainActor.assumeIsolated { reply.choice = choice }
        })))

        driver.handleDidNotFindUpdate(NSError(domain: SUSparkleErrorDomain, code: 1001))

        #expect(model.detectedUpdateItem == nil)
        #expect(model.detectedUpdateVersion == nil)
        #expect(reply.choice == nil)
        guard case .updateAvailable(let available) = model.state else {
            Issue.record("background no-update result dismissed foreground state: \(model.state)")
            return
        }
        #expect(available.appcastItem.displayVersionString == "0.64.16")
    }

    @Test func setStateEmitsOnStateChangesStream() async {
        let model = UpdateStateModel()
        var iterator = model.stateChanges().makeAsyncIterator()

        model.setState(.checking(.init(cancel: {})))
        let signal: Void? = await iterator.next()

        #expect(signal != nil)
        #expect(model.state == .checking(.init(cancel: {})))
    }

    @Test func setOverrideStateAlsoEmits() async {
        let model = UpdateStateModel()
        var iterator = model.stateChanges().makeAsyncIterator()

        model.setOverrideState(.notFound(.init(acknowledgement: {})))
        let signal: Void? = await iterator.next()

        #expect(signal != nil)
        #expect(model.overrideState == .notFound(.init(acknowledgement: {})))
    }

    @Test func progressStateChangesCoalesceBeforeDrain() {
        let model = UpdateStateModel()

        model.setState(.downloading(.init(cancel: {}, expectedLength: 100, progress: 10)))
        model.setState(.downloading(.init(cancel: {}, expectedLength: 100, progress: 50)))
        model.setState(.downloading(.init(cancel: {}, expectedLength: 100, progress: 90)))

        let changes = model.drainPendingChanges()
        #expect(changes.count == 1)
        guard case .downloading(let download) = changes.first?.state else {
            Issue.record("expected latest downloading state")
            return
        }
        #expect(download.progress == 90)
    }

    @Test func controlStateChangesStayOrderedBeforeDrain() {
        let model = UpdateStateModel()

        model.setState(.idle)
        model.setState(.checking(.init(cancel: {})))
        model.setState(.idle)

        let changes = model.drainPendingChanges()
        #expect(changes.count == 3)
        #expect(changes.map(\.state) == [.idle, .checking(.init(cancel: {})), .idle])
    }

    @Test func effectiveStatePrefersOverride() {
        let model = UpdateStateModel()
        model.setState(.idle)
        model.setOverrideState(.checking(.init(cancel: {})))
        #expect(model.effectiveState == .checking(.init(cancel: {})))
        #expect(model.showsPill)
    }

    @Test func idleWithNoDetectedUpdateHidesPill() {
        let model = UpdateStateModel()
        #expect(model.state == .idle)
        #expect(!model.showsPill)
        #expect(model.iconName == nil)
        #expect(model.text.isEmpty)
    }

    @Test func notFoundProducesTitleAndIcon() {
        let model = UpdateStateModel()
        model.setState(.notFound(.init(acknowledgement: {})))
        #expect(model.iconName == "info.circle")
        #expect(!model.text.isEmpty)
    }

    @Test func networkErrorTitleIsUserFacing() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let title = UpdateStateModel.userFacingErrorTitle(for: offline)
        #expect(title == "No Internet Connection")
    }

    @Test func normalizedVersionTrimsAndRejectsEmpty() {
        #expect(UpdateStateModel.normalizedDetectedUpdateVersion(from: "  1.2.3 ") == "1.2.3")
        #expect(UpdateStateModel.normalizedDetectedUpdateVersion(from: "   ") == nil)
    }

    // MARK: - Installer / launchd-agent failure (SUInstallationError 4005, SUAgentInvalidationError 4010)
    //
    // Domain literal "SUSparkleErrorDomain" matches the value of Sparkle's `SUSparkleErrorDomain`
    // constant, so tests don't need to import Sparkle. Title/message assertions check English
    // substrings because `String(localized:)` falls back to its `defaultValue` under the test bundle.

    /// Regression for #9660: a 4005 installation error wrapping an agent-connection timeout must
    /// explain that endpoint security can delay the helper and direct the user to the one-time
    /// manual upgrade. Generic permission/location guidance is inaccurate for this precise error.
    @Test func installerAgentFailureExplainsEndpointSecurityRecovery() {
        let underlying = NSError(
            domain: "SUSparkleErrorDomain",
            code: 10,
            userInfo: [NSLocalizedDescriptionKey: "Timeout: agent connection was never initiated"]
        )
        let err = NSError(
            domain: "SUSparkleErrorDomain",
            code: 4005,
            userInfo: [
                NSLocalizedDescriptionKey: "An error occurred while running the updater.",
                NSUnderlyingErrorKey: underlying,
            ]
        )
        let message = UpdateStateModel.userFacingErrorMessage(for: err)
        #expect(message.localizedCaseInsensitiveContains("security software"))
        #expect(message.localizedCaseInsensitiveContains("retry"))
        #expect(message.localizedCaseInsensitiveContains("restart"))
        #expect(message.localizedCaseInsensitiveContains("download"))
        #expect(!message.localizedCaseInsensitiveContains("Applications"))
    }

    @Test func installerAgentFailureHasOwnTitleAndOffersManualDownload() {
        let underlying = NSError(domain: "SUSparkleErrorDomain", code: 10)
        let err = NSError(
            domain: "SUSparkleErrorDomain",
            code: 4005,
            userInfo: [NSUnderlyingErrorKey: underlying]
        )
        #expect(UpdateStateModel.userFacingErrorTitle(for: err).contains("Start Updater"))
        let message = UpdateStateModel.userFacingErrorMessage(for: err)
        #expect(!message.localizedCaseInsensitiveContains("security software"))
        #expect(message.localizedCaseInsensitiveContains("Applications"))
        #expect(UpdateManualDownloadRecovery().url(for: err)?.absoluteString.hasSuffix("cmux-macos.dmg") == true)
    }

    @Test func agentInvalidationErrorIsTreatedAsAgentFailure() {
        let err = NSError(domain: "SUSparkleErrorDomain", code: 4010)
        #expect(UpdateStateModel.userFacingErrorTitle(for: err).contains("Start Updater"))
        let message = UpdateStateModel.userFacingErrorMessage(for: err)
        #expect(!message.localizedCaseInsensitiveContains("security software"))
        #expect(message.localizedCaseInsensitiveContains("Applications"))
        #expect(UpdateManualDownloadRecovery().url(for: err) != nil)
    }

    @Test func genericInstallFailureKeepsPermissionTitleAndOffersDownload() {
        let err = NSError(domain: "SUSparkleErrorDomain", code: 4005)
        let title = UpdateStateModel.userFacingErrorTitle(for: err)
        #expect(!title.contains("Start Updater"))
        #expect(title.contains("Permission"))
        let message = UpdateStateModel.userFacingErrorMessage(for: err)
        #expect(message.localizedCaseInsensitiveContains("Applications"))
        #expect(UpdateManualDownloadRecovery().url(for: err) != nil)
    }

    /// A 4005 wrapping a non-agent installer cause (auth failure, relaunch failure) must NOT be
    /// classified as a restart-fixable agent failure, since restarting won't help. It should fall
    /// through to the generic install-failed copy (which still offers a manual download).
    @Test(arguments: [4001, 4004])
    func installFailureWrappingNonAgentCauseIsNotAgentFailure(underlyingCode: Int) {
        let underlying = NSError(domain: "SUSparkleErrorDomain", code: underlyingCode, userInfo: [
            NSLocalizedDescriptionKey: "Authorization or relaunch failed.",
        ])
        let err = NSError(domain: "SUSparkleErrorDomain", code: 4005, userInfo: [
            NSLocalizedDescriptionKey: "An error occurred while running the updater.",
            NSUnderlyingErrorKey: underlying,
        ])
        let title = UpdateStateModel.userFacingErrorTitle(for: err)
        #expect(!title.contains("Start Updater"))
        #expect(title.contains("Permission"))
        #expect(UpdateManualDownloadRecovery().url(for: err) != nil)
    }

    /// The agent-connection text signal classifies the failure even when no underlying error is
    /// present (some Sparkle traces only carry the message on the top-level 4005).
    @Test func installFailureWithAgentTextIsAgentFailure() {
        let err = NSError(domain: "SUSparkleErrorDomain", code: 4005, userInfo: [
            NSLocalizedDescriptionKey: "An error occurred while running the updater.",
            NSLocalizedFailureReasonErrorKey: "The remote port connection was invalidated from the updater.",
        ])
        #expect(UpdateStateModel.userFacingErrorTitle(for: err).contains("Start Updater"))
        let message = UpdateStateModel.userFacingErrorMessage(for: err)
        #expect(!message.localizedCaseInsensitiveContains("security software"))
        #expect(message.localizedCaseInsensitiveContains("Applications"))
    }

    /// Some Sparkle traces carry the exact timeout only on the top-level installation error.
    @Test func installFailureWithStartupTimeoutTextExplainsEndpointSecurityRecovery() {
        let err = NSError(domain: "SUSparkleErrorDomain", code: 4005, userInfo: [
            NSLocalizedDescriptionKey: "An error occurred while running the updater.",
            NSLocalizedFailureReasonErrorKey: "Timeout: agent connection was never initiated",
        ])
        let message = UpdateStateModel.userFacingErrorMessage(for: err)
        #expect(message.localizedCaseInsensitiveContains("security software"))
        #expect(message.localizedCaseInsensitiveContains("retry"))
        #expect(message.localizedCaseInsensitiveContains("restart"))
        #expect(message.localizedCaseInsensitiveContains("download"))
        #expect(!message.localizedCaseInsensitiveContains("Applications"))
    }

    @Test func downloadErrorOffersManualDownload() {
        let err = NSError(domain: "SUSparkleErrorDomain", code: 2001)
        #expect(UpdateManualDownloadRecovery().url(for: err) != nil)
    }

    @Test(arguments: [1000, 1001, 1002, 3, 4, 3001, 3002, 4006])
    func feedSignatureAndNoUpdateErrorsDoNotOfferManualDownload(code: Int) {
        let err = NSError(domain: "SUSparkleErrorDomain", code: code)
        #expect(UpdateManualDownloadRecovery().url(for: err) == nil)
    }

    @Test func diskImageErrorStillSaysMoveToApplications() {
        let err = NSError(domain: "SUSparkleErrorDomain", code: 1003)
        let message = UpdateStateModel.userFacingErrorMessage(for: err)
        #expect(message.localizedCaseInsensitiveContains("Applications"))
        #expect(UpdateManualDownloadRecovery().url(for: err) == nil)
    }

    @Test func nonSparkleErrorHasNoManualDownload() {
        let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(UpdateManualDownloadRecovery().url(for: err) == nil)
    }
}

@MainActor
@Suite struct UpdateChannelAndNotFoundReasonTests {
    private func makeItem(_ version: String) -> SUAppcastItem {
        SUAppcastItem(dictionary: [
            "title": "cmux \(version)",
            "pubDate": "Wed, 25 Mar 2026 12:00:00 +0000",
            "enclosure": [
                "url": "https://example.com/cmux.zip",
                "length": "1024",
                "sparkle:version": version,
                "sparkle:shortVersionString": version,
            ],
        ]) ?? SUAppcastItem.empty()
    }

    /// Issue #91897: Sparkle reports `onNewerThanLatestVersion` when 2.0.0 (117) checks the
    /// stable feed (latest 0.65.2). `UpdateState.NotFound` must preserve that reason and version
    /// instead of collapsing it into "up to date".
    @Test func showUpdateNotFoundPreservesNewerThanLatestReasonAndVersion() {
        let model = UpdateStateModel()
        let driver = UpdateDriver(model: model, log: NoopUpdateLog(), clock: SystemUpdateClock())
        let latest = makeItem("0.65.2")
        let error = NSError(
            domain: SUSparkleErrorDomain,
            code: 1001,
            userInfo: [
                SPUNoUpdateFoundReasonKey: NSNumber(value: SPUNoUpdateFoundReason.onNewerThanLatestVersion.rawValue),
                SPULatestAppcastItemFoundKey: latest,
            ]
        )
        var acknowledged = false
        driver.showUpdateNotFoundWithError(error) { acknowledged = true }
        #expect(acknowledged)
        guard case .notFound(let notFound) = model.state else {
            Issue.record("expected .notFound, got \(model.state)")
            return
        }
        #expect(notFound.isNewerThanLatest)
        #expect(notFound.latestVersion == "0.65.2")
    }

    @Test func showUpdateNotFoundMarksOnLatestVersionAsNotNewer() {
        let model = UpdateStateModel()
        let driver = UpdateDriver(model: model, log: NoopUpdateLog(), clock: SystemUpdateClock())
        let latest = makeItem("2.0.0")
        let error = NSError(
            domain: SUSparkleErrorDomain,
            code: 1001,
            userInfo: [
                SPUNoUpdateFoundReasonKey: NSNumber(value: SPUNoUpdateFoundReason.onLatestVersion.rawValue),
                SPULatestAppcastItemFoundKey: latest,
            ]
        )
        driver.showUpdateNotFoundWithError(error) {}
        guard case .notFound(let notFound) = model.state else {
            Issue.record("expected .notFound, got \(model.state)")
            return
        }
        #expect(!notFound.isNewerThanLatest)
        #expect(notFound.latestVersion == "2.0.0")
    }

    /// Issue #91897 / #29765: changing `driver.ring` must never cross bundle-ID feeds or enable
    /// Sparkle channel tags on non-ring feeds; ring-capable cmux-next feeds honor `driver.ring`.
    @Test func driverFeedStaysImmutableAndAllowedChannelsHonorRingOnlyOnNightlyNext() {
        let stableFeed = "https://github.com/manaflow-ai/cmux/releases/latest/download/appcast.xml"
        let nightlyNextFeed = "https://files-next.cmux.com/nightly-next/next/appcast-arm64.xml"
        let dummyUpdater = SPUUpdater(
            hostBundle: Bundle.main,
            applicationBundle: Bundle.main,
            userDriver: UpdateDriver(model: UpdateStateModel(), log: NoopUpdateLog(), clock: SystemUpdateClock()),
            delegate: nil
        )

        let stableDriver = UpdateDriver(
            model: UpdateStateModel(),
            log: NoopUpdateLog(),
            clock: SystemUpdateClock(),
            infoFeedURLProvider: { stableFeed }
        )
        for ring in UpdateRing.allCases {
            stableDriver.ring = ring
            #expect(stableDriver.resolvedFeedURL() == stableFeed)
            #expect(stableDriver.allowedChannels(for: dummyUpdater).isEmpty)
        }

        let nextDriver = UpdateDriver(
            model: UpdateStateModel(),
            log: NoopUpdateLog(),
            clock: SystemUpdateClock(),
            infoFeedURLProvider: { nightlyNextFeed }
        )
        for ring in UpdateRing.allCases {
            nextDriver.ring = ring
            #expect(nextDriver.resolvedFeedURL() == nightlyNextFeed)
            #expect(nextDriver.allowedChannels(for: dummyUpdater) == ring.acceptedSparkleChannels)
        }
    }
}
