#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Observation
import UIKit
import UserNotifications

/// Setup's permissions page (T14 prototype, behind `devswitch.onboarding.permissions`): which of the four ways
/// to ask the page uses. Off (nil): setup as it was, with its own notifications page.
public enum PermissionsOnboardingVariant: String, CaseIterable, Identifiable, Sendable {
    /// One page of switches, iOS Settings style, all off; Continue.
    case checklist
    /// One card per permission, one decision at a time (Turn On / Not Now), then done.
    case cards
    /// One "Use Recommended" button over the list of what it turns on; Customize… shows the switches.
    case recommended
    /// Says cmux asks in context; one optional switch (folders on every Mac); Continue or Skip.
    case minimal

    public var id: String { rawValue }

    /// The switch's value in `defaults`; nil when it is off (or holds a value this build does not know).
    public static func current(in defaults: UserDefaults = .standard) -> PermissionsOnboardingVariant? {
        PermissionsOnboardingVariant(rawValue: DevSwitch.onboardingPermissions.current(in: defaults))
    }

    /// The page asks for notifications itself, so setup plans no notifications page after it. Minimal asks only
    /// for folders: setup's own notifications page still follows it.
    public var asksForNotifications: Bool { self != .minimal }

    /// What the page offers, in its order (Sign-ins from Macs only once the account has a Mac).
    public var offers: [OnboardingPermission] {
        self == .minimal ? [.macFolders] : OnboardingPermission.allCases
    }
}

/// One permission the page can turn on. Only what the app really has: folders on the Macs (``MacFolderAccess``),
/// notifications, the local network (Info.plist's NSLocalNetworkUsageDescription), sign-ins from Macs
/// (``MacSignIns``). Nothing for Live Activities, Focus, the camera, photos or Face ID: the app asks for those
/// where they are used, or has none.
public enum OnboardingPermission: String, CaseIterable, Identifiable, Sendable {
    case macFolders, notifications, localNetwork, macSignIns

    public var id: String { rawValue }

    /// Asked through an iOS alert: the page shows the alert when it is turned on, and can't turn it off again
    /// (iOS Settings can).
    public var isSystem: Bool { self == .notifications || self == .localNetwork }

    public var symbol: String {
        switch self {
        case .macFolders: "folder"
        case .notifications: "bell.badge"
        case .localNetwork: "wifi"
        case .macSignIns: "person.badge.key"
        }
    }

    public var title: String {
        switch self {
        case .macFolders: String(localized: "All folders on your Macs", bundle: .module)
        case .notifications: String(localized: "Notifications", bundle: .module)
        case .localNetwork: String(localized: "Local network", bundle: .module)
        case .macSignIns: String(localized: "Sign-ins from Macs", bundle: .module)
        }
    }

    /// The one line under the title: what it is for.
    public var why: String {
        switch self {
        case .macFolders: String(localized: "Browse and open any folder cmux can open on your Macs, without asking for each Mac.", bundle: .module)
        case .notifications: String(localized: "Know when an agent needs you or finishes, without opening cmux.", bundle: .module)
        case .localNetwork: String(localized: "Reach a Mac on the same Wi-Fi directly, for a faster, private link.", bundle: .module)
        case .macSignIns: String(localized: "Pages your Macs open here arrive signed in, with the Mac browser's sign-in.", bundle: .module)
        }
    }

    /// The rest, for a card or an open disclosure.
    public var details: String {
        switch self {
        case .macFolders:
            String(localized: "What your \(CmuxMobileDevice.name) sees is what cmux on the Mac can open. Desktop, Documents and Downloads show only when the Mac gave cmux Full Disk Access. Each Mac can still turn it off in cmux Settings > Mobile.", bundle: .module)
        case .notifications:
            String(localized: "A request to approve, a finished task, a word from Chief. iOS asks you next; you can change it later in iOS Settings > Notifications.", bundle: .module)
        case .localNetwork:
            String(localized: "Without it, cmux still reaches your Macs over the internet. iOS asks you next; you can change it later in iOS Settings > Privacy & Security > Local Network.", bundle: .module)
        case .macSignIns:
            String(localized: "Every Mac in your account now brings its sign-ins without asking; a Mac added later asks. They stay on this \(CmuxMobileDevice.name) until they expire, as on the Mac. On each Mac, Share Cookies and Site Data on iPhone must be on in cmux Settings > Mobile.", bundle: .module)
        }
    }
}

/// Where a permission iOS asks for stands on this iPhone, as far as the page knows.
public enum PermissionAnswer: String, Sendable, Equatable {
    /// iOS has not asked yet (turning it on shows the alert).
    case notAsked
    /// The alert is up.
    case asking
    case on
    /// The person said no, now or before: only iOS Settings turns it on.
    case off
    /// It can't be asked now (the local network with no Wi-Fi address).
    case unavailable
}

/// The page's state and what it writes, apart from its views: which switches are on, the iOS answers, the cards'
/// place, and ``apply()``, which writes exactly the chosen app permissions on Continue (iOS ones are asked the
/// moment they are turned on, as the HIG wants a control that leads to the system alert to do).
@MainActor
@Observable
public final class PermissionsOnboardingModel {
    /// The iOS side: what iOS says now, and its alerts. ``live`` is the real one; the screenshot demo and tests
    /// pass stand-ins, so they never show a real alert or change the simulator's settings.
    public struct System {
        public var notifications: @MainActor () async -> PermissionAnswer
        public var requestNotifications: @MainActor () async -> PermissionAnswer
        public var localNetwork: @MainActor () -> PermissionAnswer
        public var requestLocalNetwork: @MainActor () async -> PermissionAnswer

        public init(notifications: @escaping @MainActor () async -> PermissionAnswer,
                    requestNotifications: @escaping @MainActor () async -> PermissionAnswer,
                    localNetwork: @escaping @MainActor () -> PermissionAnswer,
                    requestLocalNetwork: @escaping @MainActor () async -> PermissionAnswer) {
            self.notifications = notifications
            self.requestNotifications = requestNotifications
            self.localNetwork = localNetwork
            self.requestLocalNetwork = requestLocalNetwork
        }

        /// iOS itself: `UNUserNotificationCenter` (and the push token when granted, on a build signed for push,
        /// as setup's notifications page does) and ``LocalNetworkPrompt`` (a prototype probe).
        public static var live: System {
            System(
                notifications: {
                    switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
                    case .notDetermined: .notAsked
                    case .denied: .off
                    default: .on
                    }
                },
                requestNotifications: {
                    let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
                    // The token goes to the service once this phone is registered with its team.
                    if granted, BuildCapabilities.current.push { UIApplication.shared.registerForRemoteNotifications() }
                    return granted ? .on : .off
                },
                localNetwork: { LocalNetworkPrompt.lastOutcome().answer },
                requestLocalNetwork: { await LocalNetworkPrompt.ask().answer }
            )
        }
    }

    /// What the page wrote when it ended, for the demo's result and the tests.
    public struct Applied: Equatable, Sendable {
        /// ``MacFolderAccess/allowsAllMacs`` after the page.
        public var allowsAllMacs: Bool
        /// Macs the page set to Always Allow sign-ins.
        public var signInsAlways: [String]
        /// Macs the page set back to Ask (sign-ins were on when it opened and the person turned them off).
        public var signInsAsk: [String]
        /// Whether the page wrote anything (Skip, Not Now: false).
        public var wrote: Bool

        public init(allowsAllMacs: Bool, signInsAlways: [String] = [], signInsAsk: [String] = [], wrote: Bool) {
            self.allowsAllMacs = allowsAllMacs
            self.signInsAlways = signInsAlways
            self.signInsAsk = signInsAsk
            self.wrote = wrote
        }
    }

    /// The permissions "Use Recommended" turns on. Not sign-ins from Macs: a Mac's cookies on the phone without
    /// asking is a trust call the person makes for themselves (Customize… has it).
    public static let recommended: [OnboardingPermission] = [.macFolders, .notifications, .localNetwork]

    public let variant: PermissionsOnboardingVariant
    /// The account's Macs when the page opened (Sign-ins from Macs sets each one).
    public let macs: [MacDevice]
    /// The app permissions switched on (folders, sign-ins); written by ``apply()``.
    public private(set) var chosen: Set<OnboardingPermission>
    /// iOS's answers for notifications and the local network.
    public private(set) var answers: [OnboardingPermission: PermissionAnswer] = [:]
    /// ``load()`` has read iOS's answers.
    public private(set) var loaded = false
    /// Cards: the permissions the cards ask about (iOS ones already answered are left out), and which is up.
    public private(set) var cards: [OnboardingPermission] = []
    public private(set) var cardIndex = 0
    /// Recommended: the switches are showing (Customize…).
    public var customizing = false
    /// "Use Recommended" is asking iOS, one alert after the other.
    public private(set) var working = false
    /// Set once the page ended.
    public private(set) var applied: Applied?

    @ObservationIgnored private let folders: MacFolderAccess
    @ObservationIgnored private let signIns: MacSignIns
    @ObservationIgnored private let system: System
    /// What was on when the page opened: a switch turned off writes it off; one never touched writes nothing new.
    @ObservationIgnored private let initiallyOn: Set<OnboardingPermission>

    public init(variant: PermissionsOnboardingVariant, macs: [MacDevice],
                folders: MacFolderAccess = .shared, signIns: MacSignIns = .shared, system: System = .live) {
        self.variant = variant
        self.macs = macs
        self.folders = folders
        self.signIns = signIns
        self.system = system
        var on: Set<OnboardingPermission> = []
        if folders.allowsAllMacs { on.insert(.macFolders) }
        if !macs.isEmpty, macs.allSatisfy({ signIns.choice(for: $0.id) == .always }) { on.insert(.macSignIns) }
        initiallyOn = on
        // The page's switches start as things are (off on a first run): never Off over something that is on.
        chosen = on
    }

    /// What the page offers: the variant's list, without sign-ins when the account has no Mac to set.
    public var offered: [OnboardingPermission] {
        variant.offers.filter { $0 != .macSignIns || !macs.isEmpty }
    }

    /// The recommended permissions this page offers.
    public var recommendedHere: [OnboardingPermission] { Self.recommended.filter(offered.contains) }

    /// Reads iOS's answers once, then lays out the cards.
    public func load() async {
        guard !loaded else { return }
        answers[.notifications] = await system.notifications()
        answers[.localNetwork] = system.localNetwork()
        cards = offered.filter { !$0.isSystem || canChange($0) }
        loaded = true
    }

    public func answer(_ permission: OnboardingPermission) -> PermissionAnswer {
        answers[permission] ?? .notAsked
    }

    /// The switch reads on: chosen (app), or on or being asked (iOS).
    public func isOn(_ permission: OnboardingPermission) -> Bool {
        guard permission.isSystem else { return chosen.contains(permission) }
        return [.on, .asking].contains(answer(permission))
    }

    /// The person can flip it here: always for the app's own; an iOS one only before iOS has answered.
    public func canChange(_ permission: OnboardingPermission) -> Bool {
        guard permission.isSystem else { return true }
        return [.notAsked, .unavailable].contains(answer(permission))
    }

    /// The line under the title: what it is for, or where it stands once iOS has answered.
    public func line(for permission: OnboardingPermission) -> String {
        switch (permission, answer(permission)) {
        case (.notifications, .on): String(localized: "On. You can turn them off in iOS Settings > Notifications.", bundle: .module)
        case (.notifications, .off): String(localized: "Off for cmux. Turn them on in iOS Settings > Notifications.", bundle: .module)
        case (.localNetwork, .on): String(localized: "On. You can turn it off in iOS Settings > Privacy & Security > Local Network.", bundle: .module)
        case (.localNetwork, .off): String(localized: "Off for cmux. Turn it on in iOS Settings > Privacy & Security > Local Network.", bundle: .module)
        case (.localNetwork, .unavailable): String(localized: "Join a Wi-Fi network first. iOS also asks when cmux first reaches a Mac nearby.", bundle: .module)
        case (_, .asking): String(localized: "Waiting for your answer…", bundle: .module)
        default: permission.why
        }
    }

    /// Flips a switch. An app permission is only remembered (``apply()`` writes it); turning an iOS one on shows
    /// iOS's alert now, and its answer sets the switch. An iOS one can't be turned off here.
    public func set(_ permission: OnboardingPermission, on: Bool) async {
        guard permission.isSystem else {
            if on { chosen.insert(permission) } else { chosen.remove(permission) }
            return
        }
        guard on, canChange(permission) else { return }
        answers[permission] = .asking
        let answer: PermissionAnswer
        if permission == .notifications {
            answer = await system.requestNotifications()
        } else {
            answer = await system.requestLocalNetwork()
        }
        answers[permission] = answer
    }

    /// Writes the chosen app permissions: folders on every Mac (``MacFolderAccess/setAllowsAllMacs(_:)``), and
    /// sign-ins from each of the account's Macs (Always Allow, or back to Ask when the person turned it off here).
    @discardableResult
    public func apply() -> Applied {
        var always: [String] = []
        var ask: [String] = []
        if offered.contains(.macFolders), chosen.contains(.macFolders) != initiallyOn.contains(.macFolders) {
            folders.setAllowsAllMacs(chosen.contains(.macFolders))
        }
        if offered.contains(.macSignIns) {
            if chosen.contains(.macSignIns) {
                for mac in macs where signIns.choice(for: mac.id) != .always {
                    signIns.setChoice(.always, for: mac.id)
                    always.append(mac.id)
                }
            } else if initiallyOn.contains(.macSignIns) {
                for mac in macs where signIns.choice(for: mac.id) == .always {
                    signIns.setChoice(.ask, for: mac.id)
                    ask.append(mac.id)
                }
            }
        }
        let result = Applied(allowsAllMacs: folders.allowsAllMacs, signInsAlways: always, signInsAsk: ask, wrote: true)
        applied = result
        return result
    }

    /// Skip, Not Now: nothing is written (an iOS answer already given stays, as iOS keeps it).
    @discardableResult
    public func skip() -> Applied {
        let result = Applied(allowsAllMacs: folders.allowsAllMacs, wrote: false)
        applied = result
        return result
    }

    /// "Use Recommended": turns on ``recommended`` (iOS's alerts one after the other), then writes.
    @discardableResult
    public func useRecommended() async -> Applied {
        working = true
        defer { working = false }
        for permission in recommendedHere {
            if permission.isSystem {
                if canChange(permission) { await set(permission, on: true) }
            } else {
                chosen.insert(permission)
            }
        }
        return apply()
    }

    // MARK: Cards

    /// The card up now; nil once every card is answered.
    public var currentCard: OnboardingPermission? {
        cards.indices.contains(cardIndex) ? cards[cardIndex] : nil
    }

    /// Every card is answered.
    public var cardsDone: Bool { loaded && currentCard == nil }

    /// The person answered the card up now: Turn On (an iOS one shows its alert), or Not Now.
    public func answerCard(turnOn: Bool) async {
        guard let card = currentCard else { return }
        if turnOn {
            await set(card, on: true)
        } else if !card.isSystem {
            chosen.remove(card)
        }
        // A second tap while the alert was up answered nothing new.
        if currentCard == card { cardIndex += 1 }
    }
}
#endif
