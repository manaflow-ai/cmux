#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileOnboarding

/// Setup's permissions page (T14 prototype): what each variant writes when it ends. Folders turn on
/// ``MacFolderAccess/allowsAllMacs``, sign-ins set every Mac of the account to Always Allow, iOS's permissions are
/// asked the moment they are turned on, and a skipped page writes nothing.
@MainActor
@Suite struct PermissionsOnboardingTests {
    /// The stores over a defaults suite of the test's own, two Macs, and stand-ins for iOS that count its alerts.
    @MainActor
    final class Rig {
        let defaults: UserDefaults
        let folders: MacFolderAccess
        let signIns: MacSignIns
        let macs = [MacDevice(id: "mac-a", name: "MacBook Pro", isOnline: true),
                    MacDevice(id: "mac-b", name: "Studio", isOnline: false)]
        var notifications: PermissionAnswer
        var localNetwork: PermissionAnswer
        /// What iOS answers each alert.
        var allows = true
        private(set) var alerts: [OnboardingPermission] = []

        init(notifications: PermissionAnswer = .notAsked, localNetwork: PermissionAnswer = .notAsked, foldersOff: Bool = true) {
            let suite = "permissions-onboarding-tests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            folders = MacFolderAccess(defaults: defaults)
            // A phone whose person turned Allow All Macs off: a new phone has it on (T99), and these
            // tests check what the page's folders switch writes.
            if foldersOff { folders.setAllowsAllMacs(false) }
            signIns = MacSignIns(defaults: defaults)
            self.notifications = notifications
            self.localNetwork = localNetwork
        }

        func model(_ variant: PermissionsOnboardingVariant, macs: [MacDevice]? = nil) -> PermissionsOnboardingModel {
            PermissionsOnboardingModel(variant: variant, macs: macs ?? self.macs, folders: folders, signIns: signIns, system: .init(
                notifications: { [self] in notifications },
                requestNotifications: { [self] in
                    alerts.append(.notifications)
                    notifications = allows ? .on : .off
                    return notifications
                },
                localNetwork: { [self] in localNetwork },
                requestLocalNetwork: { [self] in
                    alerts.append(.localNetwork)
                    localNetwork = allows ? .on : .off
                    return localNetwork
                }
            ))
        }

        var alwaysMacs: [String] { macs.map(\.id).filter { signIns.choice(for: $0) == .always } }
    }

    // MARK: Checklist

    /// T99: on a new phone every Mac's folders are already allowed, so the page's folders switch opens
    /// on, and Continue leaves it on without saving anything.
    @Test func aNewPhonesPageOpensWithFoldersOn() async {
        let rig = Rig(foldersOff: false)
        let model = rig.model(.checklist)
        await model.load()
        #expect(model.isOn(.macFolders))
        let applied = model.apply()
        #expect(rig.folders.allowsAllMacs && applied.allowsAllMacs)
        #expect(rig.defaults.object(forKey: MacFolderAccess.allMacsKey) == nil)
    }

    @Test func checklistFoldersOnlyTurnsOnEveryMacsFoldersAndNothingElse() async {
        let rig = Rig()
        let model = rig.model(.checklist)
        await model.load()
        #expect(model.offered == [.macFolders, .notifications, .localNetwork, .macSignIns])
        #expect(model.offered.allSatisfy { !model.isOn($0) }, "every switch starts off")
        await model.set(.macFolders, on: true)
        #expect(!rig.folders.allowsAllMacs, "nothing is written before Continue")
        let applied = model.apply()
        #expect(rig.folders.allowsAllMacs)
        #expect(applied.allowsAllMacs && applied.wrote)
        #expect(rig.alwaysMacs.isEmpty && applied.signInsAlways.isEmpty)
        #expect(rig.alerts.isEmpty, "no iOS alert for a switch that stayed off")
    }

    @Test func checklistSignInsSetEveryMacToAlwaysAllow() async {
        let rig = Rig()
        let model = rig.model(.checklist)
        await model.load()
        await model.set(.macSignIns, on: true)
        let applied = model.apply()
        #expect(rig.alwaysMacs == ["mac-a", "mac-b"])
        #expect(applied.signInsAlways == ["mac-a", "mac-b"])
        #expect(!rig.folders.allowsAllMacs)
    }

    @Test func checklistContinueWithEverythingOffWritesNothing() async {
        let rig = Rig()
        let model = rig.model(.checklist)
        await model.load()
        await model.set(.macFolders, on: true)
        await model.set(.macFolders, on: false)
        model.apply()
        #expect(!rig.folders.allowsAllMacs)
        #expect(rig.alwaysMacs.isEmpty)
        #expect(rig.defaults.object(forKey: MacFolderAccess.allMacsKey) as? Bool != true)
    }

    /// Turning an iOS permission on shows iOS's alert at once (the HIG's custom control leads to it), and its
    /// answer is the switch; once answered it can't be flipped here.
    @Test func turningNotificationsOnAsksIOSAtOnce() async {
        let rig = Rig()
        rig.allows = false
        let model = rig.model(.checklist)
        await model.load()
        #expect(model.canChange(.notifications))
        await model.set(.notifications, on: true)
        #expect(rig.alerts == [.notifications])
        #expect(model.answer(.notifications) == .off)
        #expect(!model.isOn(.notifications) && !model.canChange(.notifications))
        await model.set(.notifications, on: true)
        #expect(rig.alerts == [.notifications], "iOS asks once")
    }

    @Test func iOSAnswersGivenBeforeThePageShowAsTheyAre() async {
        let rig = Rig(notifications: .on, localNetwork: .off)
        let model = rig.model(.checklist)
        await model.load()
        #expect(model.isOn(.notifications) && !model.canChange(.notifications))
        #expect(!model.isOn(.localNetwork) && !model.canChange(.localNetwork))
        #expect(model.line(for: .localNetwork).contains("Settings"))
    }

    /// A switch that opens on (folders already allowed on every Mac) and is turned off writes it off; one left
    /// alone writes nothing new.
    @Test func switchesOpenAsThingsAreAndTurningOneOffWritesItOff() async {
        let rig = Rig()
        rig.folders.setAllowsAllMacs(true)
        for mac in rig.macs { rig.signIns.setChoice(.always, for: mac.id) }
        let model = rig.model(.checklist)
        await model.load()
        #expect(model.isOn(.macFolders) && model.isOn(.macSignIns))
        await model.set(.macSignIns, on: false)
        let applied = model.apply()
        #expect(rig.folders.allowsAllMacs, "left on")
        #expect(rig.alwaysMacs.isEmpty)
        #expect(applied.signInsAsk == ["mac-a", "mac-b"])
    }

    @Test func noMacsMeansNoSignInsRow() async {
        let rig = Rig()
        let model = rig.model(.checklist, macs: [])
        #expect(!model.offered.contains(.macSignIns))
    }

    // MARK: Cards

    @Test func cardsWriteWhatWasTurnedOnOneCardAtATime() async {
        let rig = Rig()
        let model = rig.model(.cards)
        await model.load()
        #expect(model.cards == [.macFolders, .notifications, .localNetwork, .macSignIns])
        #expect(model.currentCard == .macFolders)
        await model.answerCard(turnOn: true)
        #expect(model.currentCard == .notifications)
        await model.answerCard(turnOn: true)
        #expect(rig.alerts == [.notifications], "Turn On… shows iOS's alert")
        await model.answerCard(turnOn: false)
        await model.answerCard(turnOn: false)
        #expect(model.cardsDone)
        model.apply()
        #expect(rig.folders.allowsAllMacs)
        #expect(rig.alwaysMacs.isEmpty, "Not Now on sign-ins")
        #expect(rig.alerts == [.notifications], "Not Now on the local network shows no alert")
    }

    @Test func cardsLeaveOutWhatIOSAlreadyAnswered() async {
        let rig = Rig(notifications: .on, localNetwork: .off)
        let model = rig.model(.cards)
        await model.load()
        #expect(model.cards == [.macFolders, .macSignIns])
    }

    @Test func cardsSkippedAtTheFirstCardWriteNothing() async {
        let rig = Rig()
        let model = rig.model(.cards)
        await model.load()
        let applied = model.apply()
        #expect(!rig.folders.allowsAllMacs && rig.alwaysMacs.isEmpty && rig.alerts.isEmpty)
        #expect(!applied.allowsAllMacs)
    }

    // MARK: Recommended

    /// Use Recommended: folders, then iOS's two alerts; never sign-ins (a trust call the person makes).
    @Test func useRecommendedTurnsOnTheRecommendedSet() async {
        let rig = Rig()
        let model = rig.model(.recommended)
        await model.load()
        #expect(model.recommendedHere == [.macFolders, .notifications, .localNetwork])
        let applied = await model.useRecommended()
        #expect(rig.folders.allowsAllMacs && applied.allowsAllMacs)
        #expect(rig.alerts == [.notifications, .localNetwork])
        #expect(rig.alwaysMacs.isEmpty, "sign-ins are not recommended")
        #expect(!model.working)
    }

    @Test func useRecommendedDoesNotAskIOSAgain() async {
        let rig = Rig(notifications: .off)
        let model = rig.model(.recommended)
        await model.load()
        await model.useRecommended()
        #expect(rig.alerts == [.localNetwork])
    }

    @Test func recommendedCustomizedWritesOnlyTheSwitches() async {
        let rig = Rig()
        let model = rig.model(.recommended)
        await model.load()
        model.customizing = true
        await model.set(.macSignIns, on: true)
        model.apply()
        #expect(!rig.folders.allowsAllMacs)
        #expect(rig.alwaysMacs == ["mac-a", "mac-b"])
        #expect(rig.alerts.isEmpty)
    }

    @Test func notNowWritesNothing() async {
        let rig = Rig()
        let model = rig.model(.recommended)
        await model.load()
        let applied = model.skip()
        #expect(!applied.wrote)
        #expect(!rig.folders.allowsAllMacs && rig.alwaysMacs.isEmpty && rig.alerts.isEmpty)
    }

    // MARK: Minimal

    @Test func minimalOffersOnlyFoldersAndContinueWritesThem() async {
        let rig = Rig()
        let model = rig.model(.minimal)
        await model.load()
        #expect(model.offered == [.macFolders])
        await model.set(.macFolders, on: true)
        model.apply()
        #expect(rig.folders.allowsAllMacs)
        #expect(rig.alwaysMacs.isEmpty && rig.alerts.isEmpty)
    }

    @Test func minimalSkipWritesNothingEvenWithTheSwitchOn() async {
        let rig = Rig()
        let model = rig.model(.minimal)
        await model.load()
        await model.set(.macFolders, on: true)
        model.skip()
        #expect(!rig.folders.allowsAllMacs)
    }

    // MARK: Switch and probe

    @Test func theSwitchPicksTheVariant() {
        let suite = "permissions-onboarding-switch-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(PermissionsOnboardingVariant.current(in: defaults) == nil, "off by default")
        for variant in PermissionsOnboardingVariant.allCases {
            defaults.set(variant.rawValue, forKey: DevSwitch.onboardingPermissions.key)
            #expect(PermissionsOnboardingVariant.current(in: defaults) == variant)
            #expect(DevSwitch.onboardingPermissions.allows(variant.rawValue))
        }
        defaults.set("bogus", forKey: DevSwitch.onboardingPermissions.key)
        #expect(PermissionsOnboardingVariant.current(in: defaults) == nil)
        defaults.set("off", forKey: DevSwitch.onboardingPermissions.key)
        #expect(PermissionsOnboardingVariant.current(in: defaults) == nil)
    }

    /// The local network probe's address: the first other host on the phone's own private subnet.
    @Test func localNetworkProbeTargetsAnotherHostOnThePhonesSubnet() {
        func ip(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 { a << 24 | b << 16 | c << 8 | d }
        let slash24: UInt32 = 0xFFFF_FF00
        #expect(LocalNetworkPrompt.probeHost(address: ip(192, 168, 1, 23), netmask: slash24) == ip(192, 168, 1, 1))
        #expect(LocalNetworkPrompt.probeHost(address: ip(192, 168, 1, 1), netmask: slash24) == ip(192, 168, 1, 2))
        #expect(LocalNetworkPrompt.probeHost(address: ip(10, 0, 7, 9), netmask: 0xFFFF_0000) == ip(10, 0, 0, 1))
        #expect(LocalNetworkPrompt.probeHost(address: ip(172, 20, 3, 4), netmask: slash24) == ip(172, 20, 3, 1))
        // Not a private LAN (a carrier's or a public address), or no other host on the subnet.
        #expect(LocalNetworkPrompt.probeHost(address: ip(100, 64, 1, 2), netmask: slash24) == nil)
        #expect(LocalNetworkPrompt.probeHost(address: ip(17, 1, 2, 3), netmask: slash24) == nil)
        #expect(LocalNetworkPrompt.probeHost(address: ip(172, 32, 0, 5), netmask: slash24) == nil)
        #expect(LocalNetworkPrompt.probeHost(address: ip(192, 168, 1, 23), netmask: 0xFFFF_FFFE) == nil)
        #expect(LocalNetworkPrompt.probeHost(address: ip(192, 168, 1, 23), netmask: 0xFFFF_FFFF) == nil)
    }
}
#endif
