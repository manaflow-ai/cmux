import Foundation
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
        if let choice { defaults.set(choice, forKey: EditionPreference.key) }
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
            == EditionPreference.nextFeedURL(for: .stable))
        #expect(EditionPreference.nextFeedURL(for: .nightly, architecture: .arm64) == nil,
                "NEXT NIGHTLY is signed with another key, so classic NIGHTLY could not install it")
    }

    /// Try cmux NEXT whose check finds no NEXT update must not leave classic reading only NEXT's feed.
    @Test func aNextChoiceWithNoUpdateFoundGoesAway() throws {
        let driver = try driver(EditionPreference.nextValue, feed: Self.stableFeed)
        driver.settleEditionChoice()
        #expect(EditionPreference.current(driver.editionDefaults) == nil)
        driver.editionDefaults.set(EditionPreference.nextValue, forKey: EditionPreference.key)
        driver.nextUpdateFoundThisCycle = true
        driver.settleEditionChoice()
        #expect(EditionPreference.current(driver.editionDefaults) == EditionPreference.nextValue)
        #expect(!driver.nextUpdateFoundThisCycle)
    }

    /// cmux NEXT is Apple silicon only, has no RC for classic, and a fork's feed is not cmux's.
    @Test func tryNextIsOfferedOnlyWhereNextShips() {
        #expect(EditionPreference.canTryNext(infoFeedURL: Self.stableFeed, architecture: .arm64))
        #expect(!EditionPreference.canTryNext(infoFeedURL: Self.nightlyFeed, architecture: .arm64))
        #expect(!EditionPreference.canTryNext(infoFeedURL: Self.stableFeed, architecture: .x86_64))
        #expect(!EditionPreference.canTryNext(infoFeedURL: "https://files.cmux.com/rc/appcast.xml", architecture: .arm64))
        #expect(!EditionPreference.canTryNext(infoFeedURL: "https://example.com/fork/appcast.xml", architecture: .arm64))
    }
}
