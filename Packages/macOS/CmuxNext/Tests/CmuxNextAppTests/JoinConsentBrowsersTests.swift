@testable import CmuxNextServer
import CmuxNextSettingsWindow
import Foundation
import Testing
@testable import CmuxNextApp

/// Settings > Devices' "Allow my signed-in browsers" (acpmux's `signedInBrowsers`): off until the person turns it
/// on for the account they are signed in with, shown whatever the Labs switch, drawn only from acpmux's record,
/// and off at once.
@MainActor @Suite(.serialized) struct JoinConsentBrowsersTests {
    typealias Fake = JoinConsentTests.Fake

    private func made(_ change: (Fake) -> Void = { _ in }) -> (Fake, JoinConsentModel) {
        let fake = Fake()
        fake.record.signedInBrowsers = false
        change(fake)
        return (fake, JoinConsentModel(services: fake.services(), surfaces: [.signedInBrowsers]))
    }

    private struct Page {
        var joined: String?, error: String?, turnOff: String?, known: Bool?, on: Bool?, surfaces: [String]
    }

    private func page(_ model: JoinConsentModel) throws -> Page {
        let data = try #require(model.browsersPageData())
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let switches = try #require(json["switches"] as? [[String: Any]])
        return Page(joined: json["joined"] as? String, error: json["error"] as? String, turnOff: json["revoke_all"] as? String,
                    known: json["known"] as? Bool, on: switches.first?["on"] as? Bool, surfaces: switches.compactMap { $0["surface"] as? String })
    }

    @Test func itStartsOffNamesTheAccountAndShowsOnlyItsOwnSwitch() async throws {
        let (_, model) = made()
        #expect(model.browsersPageData() == nil, "nothing before the first read")
        await model.refresh()
        let page = try page(model)
        #expect(page.surfaces == ["signedInBrowsers"] && page.on == false && page.known == true)
        #expect(page.joined == JoinConsentStrings.browsersAccount("ada@example.com"))
        #expect(page.error == nil && page.turnOff == nil)
    }

    /// The team's group keeps its three switches, and a browser grant is never read out of another consent.
    @Test func theTeamsGroupHasNoBrowserSwitchAndNoOtherConsentImpliesIt() async throws {
        let (fake, model) = made()
        fake.record = JoinConsentRecord(screen: true, control: true, signedInMachines: true, signedInBrowsers: false)
        await model.refresh()
        #expect(try page(model).on == false)
        let team = JoinConsentModel(services: fake.services())
        await team.refresh()
        let data = try #require(team.pageData())
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((json["switches"] as? [[String: Any]])?.compactMap { $0["surface"] as? String } == ["screen", "control", "signedInMachines"])
    }

    @Test func thePersonTurnsItOnAfterTheConfirmAndOffWithoutOne() async throws {
        let (fake, model) = made()
        await model.refresh()
        #expect(await model.set(.signedInBrowsers, on: true) == nil)
        #expect(fake.confirms == ["signedInBrowsers"])
        #expect(try page(model).on == true)
        #expect(await model.set(.signedInBrowsers, on: false) == nil)
        #expect(fake.confirms.count == 1, "off asks nothing")
        #expect(fake.writes == ["signedInBrowsers true", "signedInBrowsers false"])
        #expect(try page(model).on == false)
    }

    /// The switch shows acpmux's record, not what was pressed: a grant or revoke made elsewhere shows at the next
    /// read, and a write acpmux does not take leaves it as it was, with the reason.
    @Test func theSwitchIsAcpmuxsRecordNeverACopy() async throws {
        let (fake, model) = made()
        await model.refresh()
        fake.record.signedInBrowsers = true
        await model.refresh()
        #expect(try page(model).on == true)
        fake.takes = false
        #expect(await model.set(.signedInBrowsers, on: false) == JoinConsentStrings.offFailed)
        let failed = try page(model)
        #expect(failed.on == true && failed.error == JoinConsentStrings.offFailed, "still on at acpmux, so still on here")
        fake.takes = true
        fake.record.signedInBrowsers = false
        await model.refresh()
        #expect(try page(model).on == false)
    }

    /// acpmux honors the grant whatever the Labs switch, so the app's model for it is always enabled; the team's
    /// is not.
    @Test func theAppsSwitchDoesNotDependOnTheLabsSwitch() {
        let services = AppServices(environment: AppEnvironment.current([:]))
        #expect(services.settingsWindow.browserConsent.enabled)
        #expect(!services.joinConsent.enabled)
        #expect(services.settingsWindow.browserConsent.surfaces == [.signedInBrowsers])
    }

    @Test func aMacNotJoinedOrRevokedSaysSoAndTurnsNothingOn() async throws {
        for status in [JoinStatus(credentialPresent: false), JoinStatus(credentialPresent: true, revoked: true, userId: "user_ada")] {
            let (fake, model) = made { $0.status = status }
            await model.refresh()
            let page = try page(model)
            #expect(page.joined == JoinConsentStrings.browsersNotJoined && page.known == false && page.on == false && page.error == nil)
            #expect(await model.set(.signedInBrowsers, on: true) == JoinConsentStrings.notJoined)
            #expect(fake.confirms.isEmpty && fake.writes.isEmpty)
        }
    }

    /// The grant is for the account this Mac is joined with, so only that account's own person turns it on; one that
    /// is on can be turned off by anyone at this Mac.
    @Test func onlyTheJoinedAccountsPersonTurnsItOnButOffAlwaysWorks() async throws {
        let cases: [(JoinConsentAccount?, String?, String)] = [
            (JoinConsentAccount(id: "user_bob", email: "bob@example.com"), "user_ada", JoinConsentStrings.browsersOtherAccount("user_ada")),
            (nil, "user_ada", JoinConsentStrings.browsersSignedOut),
            (JoinConsentAccount(id: "user_ada", email: nil), nil, JoinConsentStrings.browsersUnknownAccount),
        ]
        for (signedIn, joined, text) in cases {
            let (fake, model) = made {
                $0.signedIn = signedIn
                $0.status?.userId = joined
            }
            await model.refresh()
            #expect(try page(model).joined == text)
            #expect(try page(model).known == false, "\(text)")
            #expect(await model.set(.signedInBrowsers, on: true) == text)
            #expect(fake.confirms.isEmpty && fake.writes.isEmpty, "refused before the confirm")
            fake.record.signedInBrowsers = true
            await model.refresh()
            #expect(try page(model).known == true, "an on can be turned off")
            #expect(await model.set(.signedInBrowsers, on: false) == nil)
            #expect(fake.writes == ["signedInBrowsers false"])
        }
    }

    @Test func anAccountThatChangesDuringTheConfirmDropsTheGrant() async {
        let fake = Fake()
        fake.record.signedInBrowsers = false
        var services = fake.services()
        services.confirmOwner = { _ in
            fake.signedIn = JoinConsentAccount(id: "user_bob", email: "bob@example.com")
            return .confirmed
        }
        let model = JoinConsentModel(services: services, surfaces: [.signedInBrowsers])
        await model.refresh()
        #expect(await model.set(.signedInBrowsers, on: true) == JoinConsentStrings.browsersOtherAccount("user_ada"))
        #expect(fake.writes.isEmpty)
    }

    /// Without a record the page never shows an off nobody confirmed as a switch to press: it says why, and Turn
    /// Off still sends one.
    @Test func anUnreadRecordDisablesTheSwitchAndOffersTurnOff() async throws {
        let (fake, model) = made { $0.readFails = true }
        await model.refresh()
        let page = try page(model)
        #expect(page.known == false && page.error == JoinConsentStrings.browsersUnread && page.turnOff == JoinConsentStrings.browsersTurnOff)
        #expect(await model.set(.signedInBrowsers, on: false) == nil)
        #expect(fake.writes == ["signedInBrowsers false"])
    }

    @Test func anAcpmuxWithoutTheConsentSaysItNeedsAnUpdate() async throws {
        #expect(JoinConsentRecord.parse(["consent": ["screen": "none"]])?.signedInBrowsers == nil)
        #expect(JoinConsentRecord.parse(["consent": ["signedInBrowsers": "none"]])?.signedInBrowsers == false)
        #expect(JoinConsentRecord.parse(["consent": ["signedInBrowsers": "granted"]])?.signedInBrowsers == true)
        for arrange: (Fake) -> Void in [{ $0.record.signedInBrowsers = nil }, { $0.capable = false }] {
            let (_, model) = made(arrange)
            await model.refresh()
            let page = try page(model)
            #expect(page.known == false && page.error == JoinConsentStrings.unsupported && page.turnOff == nil)
        }
    }

    @Test func noSheetEverOffersTheBrowsersGrant() async {
        let (_, model) = made { $0.record.lastRefusal = .signedInBrowsers }
        await model.refresh()
        #expect(model.ask == nil)
        #expect(!model.refused(JoinConsentRefusal(requester: "a browser", surface: .signedInBrowsers)))
        #expect(model.ask == nil)
    }

    /// A change in acpmux's consent folder (a revoke from a command line) is read with Settings left open.
    @Test func aChangeInTheConsentFolderIsReadWhileSettingsIsOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cn-browser-consent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (fake, model) = made { $0.record.signedInBrowsers = true }
        let (reads, continuation) = AsyncStream<Bool?>.makeStream()
        model.changed = { [weak model] in continuation.yield(model?.consent?.signedInBrowsers) }
        await model.settingsOpened(folder: folder)
        var seen = reads.makeAsyncIterator()
        #expect(await seen.next() == true)
        fake.record.signedInBrowsers = false
        try Data("{}".utf8).write(to: folder.appending(path: "consent.json"))
        var last = await seen.next()
        while last == true { last = await seen.next() }
        #expect(last == false)
        model.following = nil
    }
}
