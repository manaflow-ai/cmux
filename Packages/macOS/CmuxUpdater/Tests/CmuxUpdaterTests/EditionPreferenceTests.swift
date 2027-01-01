import Foundation
import Sparkle
import Testing
@testable import CmuxUpdater

/// Classic and cmux NEXT share one app slot and one defaults domain (Aziz 2026-12-17: users switch back to classic
/// from NEXT, and "should be able to switch to cmux next again within the app"). Classic honours the shared choice:
/// after NEXT's Switch to cmux classic it never updates straight back into NEXT, and after Try cmux NEXT it reads
/// NEXT's feed for its channel.
@MainActor
@Suite struct EditionPreferenceTests {
    private func driver(_ choice: String?, feed: String) throws -> UpdateDriver {
        let suite = "EditionPreferenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        EditionPreference(defaults: defaults).set(choice)
        return UpdateDriver(model: UpdateStateModel(), log: NoopUpdateLog(), clock: SystemUpdateClock(),
                            editionDefaults: defaults, infoFeedURLProvider: { feed })
    }

    private static let stableFeed = "https://github.com/manaflow-ai/cmux/releases/latest/download/appcast.xml"
    private static let nightlyFeed = "https://files.cmux.com/nightly/appcast.xml"

    /// Numeric order of `versions` for the pick (the Sparkle comparator in the delegate).
    private static func newer(_ versions: [String]) -> (Int, Int) -> Bool {
        { versions[$0].compare(versions[$1], options: .numeric) == .orderedDescending }
    }

    @Test func classicChosenNeverTakesTheNextItem() throws {
        let driver = try driver(EditionPreference.classicValue, feed: Self.stableFeed)
        let versions = ["2.0.0", "0.65.3", "0.65.2.2"]
        #expect(driver.classicPick(versions, newer: Self.newer(versions)) == .some(1))
        let nextOnly = ["2.0.0", "2.0.1"]
        #expect(driver.classicPick(nextOnly, newer: Self.newer(nextOnly)) == .some(nil), "classic took a cmux NEXT item")
        let classicOnly = ["0.65.3"]
        #expect(driver.classicPick(classicOnly, newer: Self.newer(classicOnly)) == nil, "a classic-only feed is Sparkle's to pick")
    }

    @Test func noChoiceLeavesTheFeedAndThePickAlone() throws {
        let driver = try driver(nil, feed: Self.stableFeed)
        let versions = ["2.0.0", "0.65.3"]
        #expect(driver.classicPick(versions, newer: Self.newer(versions)) == nil)
        let resolved = UpdateFeedResolver(hostArchitecture: .arm64).resolve(infoFeedURL: Self.stableFeed)
        #expect(driver.editionFeedURL(resolved) == resolved.url)
    }

    @Test func tryNextReadsNextsFeedForTheChannel() throws {
        let stable = UpdateFeedResolver(hostArchitecture: .arm64).resolve(infoFeedURL: Self.stableFeed)
        #expect(try driver(EditionPreference.nextValue, feed: Self.stableFeed).editionFeedURL(stable)
            == UpdateFeedResolver.Channel.stable.nextEditionFeedURL())
        #expect(UpdateFeedResolver.Channel.nightly.nextEditionFeedURL(architecture: .arm64) == nil,
                "NEXT NIGHTLY is signed with another key, so classic NIGHTLY could not install it")
    }

    /// Try cmux NEXT whose check finds no NEXT update must not leave classic reading only NEXT's feed.
    @Test func aNextChoiceWithNoUpdateFoundGoesAway() throws {
        let driver = try driver(EditionPreference.nextValue, feed: Self.stableFeed)
        let choice = EditionPreference(defaults: driver.editionDefaults)
        driver.settleEditionChoice(checkFailed: true)
        #expect(choice.current == EditionPreference.nextValue, "an offline check dropped the NEXT choice")
        driver.settleEditionChoice(checkFailed: true)
        #expect(choice.current == EditionPreference.nextValue)
        driver.settleEditionChoice(checkFailed: true)
        #expect(choice.current == nil, "a NEXT feed that keeps failing left classic with no updates")
        choice.set(EditionPreference.nextValue)
        driver.settleEditionChoice(checkFailed: false)
        #expect(choice.current == nil)
        choice.set(EditionPreference.nextValue)
        driver.nextUpdateFoundThisCycle = true
        driver.settleEditionChoice(checkFailed: false)
        #expect(choice.current == EditionPreference.nextValue)
        #expect(!driver.nextUpdateFoundThisCycle)
    }

    /// A NEXT feed whose update cannot be downloaded (its file is gone) must not hold classic there: each
    /// check finds the update again, so only the failed downloads may count.
    @Test func aNextUpdateThatNeverDownloadsGivesClassicItsOwnFeedBack() throws {
        let driver = try driver(EditionPreference.nextValue, feed: Self.stableFeed)
        let choice = EditionPreference(defaults: driver.editionDefaults)
        let own = UpdateFeedResolver(hostArchitecture: .arm64).resolve(infoFeedURL: Self.stableFeed)
        let downloadFailed = NSError(domain: SUSparkleErrorDomain, code: 2001)
        for attempt in 1...EditionPreference.failedChecksAllowed {
            #expect(choice.current == EditionPreference.nextValue, "failed download \(attempt - 1) already dropped the choice")
            // The background check that only finds the update, then the install whose download fails.
            driver.nextUpdateFoundThisCycle = true
            driver.handleDidFinishUpdateCycle(.updatesInBackground, error: nil)
            driver.nextUpdateFoundThisCycle = true
            driver.handleDidFinishUpdateCycle(.updates, error: downloadFailed)
        }
        #expect(choice.current == nil, "a NEXT update that never downloads left classic with no updates")
        #expect(driver.editionFeedURL(own) == own.url)
    }

    /// Cancelling or putting off a found update is the person's own doing, not a failure.
    @Test(arguments: [4007, 4008]) func puttingOffANextUpdateKeepsTheChoice(code: Int) throws {
        let driver = try driver(EditionPreference.nextValue, feed: Self.stableFeed)
        for _ in 0..<(EditionPreference.failedChecksAllowed + 1) {
            driver.nextUpdateFoundThisCycle = true
            driver.handleDidFinishUpdateCycle(.updates, error: NSError(domain: SUSparkleErrorDomain, code: code))
        }
        #expect(EditionPreference(defaults: driver.editionDefaults).current == EditionPreference.nextValue)
    }

    /// cmux NEXT is Apple silicon only, has no RC for classic, and a fork's feed is not cmux's.
    @Test func tryNextIsOfferedOnlyWhereNextShips() {
        #expect(UpdateFeedResolver(hostArchitecture: .arm64).canTryNext(infoFeedURL: Self.stableFeed))
        #expect(!UpdateFeedResolver(hostArchitecture: .arm64).canTryNext(infoFeedURL: Self.nightlyFeed))
        #expect(!UpdateFeedResolver(hostArchitecture: .x86_64).canTryNext(infoFeedURL: Self.stableFeed))
        #expect(!UpdateFeedResolver(hostArchitecture: .arm64).canTryNext(infoFeedURL: "https://files.cmux.com/rc/appcast.xml"))
        #expect(!UpdateFeedResolver(hostArchitecture: .arm64).canTryNext(infoFeedURL: "https://example.com/fork/appcast.xml"))
    }
}
