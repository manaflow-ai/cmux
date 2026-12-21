import AppKit
@testable import CmuxNextApp
@testable import CmuxNextSidebar
@testable import CmuxNextUpdater
import Testing

/// Exercise the updater through both sidebar offers, with no feed or installer.
@MainActor @Suite(.serialized) struct MajorUpgradeNoticeTests {
    @Test(arguments: ["2.0.0", "2.0.0-rc.1", "3.2.1-nightly.101"])
    func theOfferAndRestartExplainTheChangeEvenWithoutNotes(version: String) throws {
        let updater = UpdateCardHideTests.updater(defaults: UpdateCardHideTests.defaults())
        updater.debugShowFound(version: version, asked: true)
        let offer = try #require(SidebarCardFeed.noticeCard(updater, registry: nil))
        #expect(offer.title == UpdaterStrings.majorUpgrade)
        #expect(offer.detail?.contains(version) == true)
        #expect(offer.detail?.contains(UpdaterStrings.majorUpgradeDetail) == true)
        #expect(offer.actions.map(\.id) == ["update", "release_notes"])

        updater.debugStage(version: version, notes: nil)
        let card = try #require(SidebarCardFeed.updateCard(updater))
        #expect(card.title == offer.title)
        #expect(card.workflowNotice == UpdaterStrings.majorUpgradeDetail)
        #expect(card.isEnabled && card.buttonTitle == UpdaterStrings.restartToUpdate)
        updater.closeUpdateCard(.hideVersion)
        #expect(SidebarCardFeed.updateCard(updater) == nil)
    }

    /// The trigger fires on any major bump, so a later major (2.x to 3.0) must not carry one release's changes.
    @Test func aLaterMajorUpgradeShowsOnlyTheGenericWarning() throws {
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.major-upgrade-generic", shortVersion: "2.4.0",
                                           build: "200", minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml", hasPublicKey: false)
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, prober: UpdateProber(fetcher: UpdateCardHideTests.EmptyFeed()),
                                     defaults: UpdateCardHideTests.defaults(), enableSparkle: false, recordsUpdates: false)
        updater.announcementsFetch = false
        updater.start()
        updater.debugShowFound(version: "2.9.0", asked: true)
        #expect(try #require(SidebarCardFeed.noticeCard(updater, registry: nil)).title == UpdaterStrings.noticeAvailable)
        updater.debugShowFound(version: "3.0.0", asked: true)
        let offer = try #require(SidebarCardFeed.noticeCard(updater, registry: nil))
        #expect(offer.title == UpdaterStrings.majorUpgrade)
        updater.debugStage(version: "3.0.0", notes: nil)
        let notice = try #require(SidebarCardFeed.updateCard(updater)?.workflowNotice)
        #expect(notice == UpdaterStrings.majorUpgradeDetail)
        for word in ["agent", "Terminals", "2.0"] {
            #expect(!notice.contains(word) && offer.detail?.contains(word) != true, "release-specific copy: \(word)")
        }
    }

    @Test func ordinaryOffersAndFailedChecksDoNotKeepAnEarlierWarning() throws {
        let updater = UpdateCardHideTests.updater(defaults: UpdateCardHideTests.defaults())
        for version in ["1.0.1", "1.9.0", "0.99.0", "117", "unknown", ""] {
            updater.debugShowFound(version: version, asked: true)
            let notice = try #require(SidebarCardFeed.noticeCard(updater, registry: nil))
            #expect(notice.title == UpdaterStrings.noticeAvailable)
            updater.debugStage(version: "2.0.0", notes: nil)
            #expect(updater.readyCard?.workflowNotice != nil)
            updater.debugStage(version: version, notes: nil)
            // Sparkle cannot offer an unnamed staged update without a build number.
            if version.isEmpty {
                #expect(SidebarCardFeed.updateCard(updater) == nil)
                continue
            }
            let ready = try #require(SidebarCardFeed.updateCard(updater))
            #expect(ready.workflowNotice == nil)
            #expect(ready.title == UpdaterStrings.readyToInstall)
        }
        updater.debugShowFound(version: "2.0.0", asked: true)
        updater.debugIndicatorPhase = .note(.checkFailed)
        #expect(updater.cardPresentation?.title == UpdaterStrings.noticeCheckFailed)
    }

    @Test func theWarningFitsAboveTheActionInEverySidebarLayout() throws {
        _ = NSApplication.shared
        let updater = UpdateCardHideTests.updater(defaults: UpdateCardHideTests.defaults())
        updater.debugStage(version: "2.0.0", notes: .debugFake(version: "2.0.0", changes: 7))
        var card = try #require(SidebarCardFeed.updateCard(updater))
        #expect(!card.notes.changes.isEmpty)
        card.title = "Mise à niveau majeure"
        card.closeTitle = "Masquer"
        let view = SidebarUpdateCardView(frame: .zero)
        view.configure(card)
        for layout in SidebarUpdateCardLayout.allCases {
            view.layoutOverride = layout
            for width: CGFloat in [180, 220, 360] {
                view.frame = NSRect(x: 0, y: 0, width: width, height: view.height(width: width))
                view.needsLayout = true
                view.layoutSubtreeIfNeeded()
                let heading = view.titleLabel
                #expect(heading.frame.height >= heading.size(forWidth: heading.frame.width).height)
                if width == 180 { #expect(heading.frame.height > heading.naturalSize.height) }
                #expect(heading.frame.maxY <= view.detailLabel.frame.minY)
                #expect(!heading.frame.intersects(view.closeButton.frame))
                let label = view.workflowLabel
                #expect(!label.isHidden && label.stringValue == UpdaterStrings.majorUpgradeDetail)
                #expect(label.frame.height >= label.size(forWidth: label.frame.width).height)
                #expect(label.frame.minY >= view.detailLabel.frame.maxY)
                #expect(label.frame.maxY <= (view.toggle.isHidden ? view.button.frame.minY : view.toggle.frame.minY))
                #expect(view.bounds.contains(view.button.frame))
            }
        }
    }
}
