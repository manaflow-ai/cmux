import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextServer
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextApp

/// "Your other Macs" (acpmux's `signedInMachines`): another Mac of the person asks to open here with the Labs switch
/// of the screen and control consents (`labs.machineJoin`, off by default) on or off, so its switch and its one-time
/// sheet show either way. That Labs switch alone still decides everything about Mac Screen.
@MainActor @Suite(.serialized) struct JoinConsentOtherMacsTests {
    typealias Fake = JoinConsentTests.Fake

    /// This Mac with the Labs switch off, and an ask of another Mac that nobody answered.
    private func asked() -> Fake {
        let fake = Fake()
        fake.enabled = false
        fake.record = JoinConsentRecord(lastRefusal: .signedInMachines, consentRequired: true, lastRefusalFrom: "studio-mini",
                                        signedInMachinesAskOpen: true, lastRefusalAt: 2000)
        return fake
    }

    @Test func anotherMacsAskShowsTheSheetWithTheLabsSwitchOffAndAllowGrants() async {
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(model.ask == JoinConsentRefusal(requester: "studio-mini", surface: .signedInMachines))
        #expect(await model.answer(allow: true) == nil)
        #expect(fake.writes == ["signedInMachines true"] && fake.confirms == ["signedInMachines"], "the owner confirms it")
        #expect(model.ask == nil && model.consent?.signedInMachines == true)
        #expect(await model.set(.signedInMachines, on: false) == nil)
        #expect(fake.writes == ["signedInMachines true", "signedInMachines false"])
    }

    @Test func notNowWithTheLabsSwitchOffWritesTheAnswer() async {
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(await model.answer(allow: false) == nil)
        #expect(fake.writes == ["signedInMachines false"] && fake.confirms.isEmpty)
    }

    @Test func anotherLineOrACancelledConfirmGrantsNothingWithTheLabsSwitchOff() async {
        let fake = asked()
        fake.confirm = .cancelled
        let model = JoinConsentModel(services: fake.services())
        #expect(await model.set(.signedInMachines, on: true) == JoinConsentStrings.confirmCancelled)
        fake.confirm = .confirmed
        fake.person = false
        #expect(await model.set(.signedInMachines, on: true) == JoinConsentStrings.notProven)
        fake.person = true
        fake.beforeWrite = { [unowned model] in model.grantGate.invalidate() } // a settings load as it is sent
        #expect(await model.set(.signedInMachines, on: true) == JoinConsentStrings.onFailed)
        #expect(fake.writes.isEmpty)
    }

    /// With the Labs switch off the page has the one switch, and says nothing about the screen.
    @Test func thePageShowsOnlyThatSwitchWithTheLabsSwitchOff() async throws {
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(model.shown)
        func page() throws -> [String: Any] {
            let data = try #require(model.pageData())
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        #expect(try (page()["switches"] as? [[String: Any]])?.map { $0["surface"] as? String } == ["signedInMachines"])
        #expect(try page()["help"] as? String == "", "it says nobody sees this Mac until allowed, which the Labs switch decides")
        fake.readFails = true
        await model.refresh()
        let error = try #require(try page()["error"] as? String)
        #expect(!error.contains("Mac Screen"), "Mac Screen is not refused then: \(error)")
        // The person turns the Labs switch on: all three.
        fake.readFails = false
        fake.enabled = true
        await model.featureChanged()
        #expect(try (page()["switches"] as? [[String: Any]])?.count == JoinConsentSurface.allCases.count)
        fake.enabled = false
        fake.status = JoinStatus(credentialPresent: false)
        await model.featureChanged()
        #expect(!model.shown && model.pageData() == nil, "a Mac that is not joined has no switch")
    }

    /// SECURITY: the screen and control switches keep their Labs gate.
    @Test(arguments: [JoinConsentSurface.screen, .control]) func screenAndControlAskAndGrantNothingWithTheLabsSwitchOff(surface: JoinConsentSurface) async {
        let fake = Fake()
        fake.enabled = false
        fake.record = JoinConsentRecord(lastRefusal: surface, consentRequired: true)
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(model.ask == nil && !fake.askShown)
        #expect(!model.refused(JoinConsentRefusal(requester: "lane-vm-3", surface: surface)))
        #expect(await model.set(surface, on: true) == JoinConsentStrings.changedMeanwhile)
        #expect(fake.writes.isEmpty && fake.confirms.isEmpty)
    }

    /// SECURITY: what is read with the Labs switch off gates no Mac Screen session once it is on: neither before the
    /// app follows the change, nor from a read that began before it.
    @Test func aReadWithTheLabsSwitchOffAllowsNoMacScreenOnceItIsOn() async {
        let fake = Fake()
        fake.enabled = false
        fake.record = JoinConsentRecord(screen: true, control: true, consentRequired: true, signedInMachines: true)
        fake.status = JoinStatus(credentialPresent: true, machineId: "m_1", teamId: "t_1", userId: "user_1", hubReachable: true)
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(model.permitsMacScreen(control: true), "with the switch off, as before")
        #expect(model.shareJoin == nil, "Share This Mac's own default takes only its own read")
        fake.enabled = true
        #expect(!model.permitsMacScreen(control: false), "a read from before the switch counts")
        // A read under way as the switch turns on.
        fake.enabled = false
        let base = fake.services()
        let held = JoinConsentTests.Gate()
        var asked = false
        let late = JoinConsentModel(services: JoinConsentServices(
            status: base.status, openLine: { asked = true; await held.wait(); return await base.openLine() },
            enabled: base.enabled, confirmOwner: base.confirmOwner, askShown: base.askShown, markAskShown: base.markAskShown))
        let read = Task { await late.refresh() }
        for _ in 0..<1000 where !asked { await Task.yield() }
        fake.enabled = true
        held.open()
        await read.value
        #expect(!late.permitsMacScreen(control: false), "a read that began before the switch counts")
        #expect(await late.allowsMacScreen(control: true, requester: "Studio"), "its own read decides")
    }

    /// Another Mac's ask stays up when the Labs switch moves: that switch is not about it.
    @Test func theLabsSwitchDoesNotTakeAnotherMacsAskAway() async {
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        fake.enabled = true
        await model.featureChanged()
        #expect(model.ask?.surface == .signedInMachines)
        fake.enabled = false
        await model.featureChanged()
        #expect(model.ask?.surface == .signedInMachines)
    }

    /// Each cmux on this Mac shows the ask; an answer in one closes it in the others.
    @Test(arguments: [true, false]) func anAnswerInAnotherInstallClosesTheSheet(allowed: Bool) async {
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        await model.refresh()
        #expect(model.ask != nil)
        fake.record.signedInMachines = allowed
        fake.record.signedInMachinesAskOpen = false
        await model.refresh()
        #expect(model.ask == nil && fake.writes.isEmpty)
    }

    /// The app follows acpmux's folder with the Labs switch off too, so the sheet, a panel over every app, comes with
    /// the ask: nothing here waits for the person to bring cmux to the front.
    @Test(.timeLimit(.minutes(1))) func theSheetComesWithNoActivationOfTheApp() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-other-macs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "cmux.json")
        try Data("{}".utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        #expect(!settings.snapshot.machineJoin)
        let fake = asked()
        let model = JoinConsentModel(services: fake.services())
        model.follow(settings: settings)
        defer { model.following = nil }
        for await ask in ObservationStream({ model.ask }) where ask != nil { break }
        #expect(model.ask?.requester == "studio-mini")
    }

    /// The Mac that asks says where to allow it.
    @Test func theRefusalSaysWhereToAllowIt() throws {
        let text = try #require(JoinedDialAnswer.consentRequired.reason(name: "studio-mini"))
        for part in ["studio-mini", "Settings > Devices", JoinConsentStrings.title(.signedInMachines)] {
            #expect(text.contains(part), "\(text)")
        }
    }
}
