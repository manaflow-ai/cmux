import Foundation
import Observation

/// Settings → Folders on Macs: whether this iPhone may see the folders on a Mac (every folder the
/// Mac's cmux app can read, through the Mac's `folders` service, PROTOCOL.md). One choice per Mac,
/// by its device id, as the browser's Sign-ins from Macs (Aziz, 2026-12-04). A Mac never chosen for
/// asks the first time a flow needs its folders ("Allow “cmux” to see folders on “<Mac>”?"), unless
/// the person allowed every Mac up front (onboarding's "Access all folders on your Macs",
/// ``allowsAllMacs``). The choice here is the phone's half: each Mac also records the grant for
/// this phone itself and refuses a phone that never sent one (`not_granted`), and the Mac's own
/// switch (Let iPhones Browse Folders) can stop every phone. An Allow stored here is the person's
/// standing consent: a Mac that lost the grant (its switch turned off and on, the phone paired
/// again) gets it again without asking; Don't Allow takes it back on the Mac too.
public enum MacFolderChoice: String, CaseIterable, Identifiable, Sendable, Codable {
    /// The next flow that needs this Mac's folders asks first (Allow / Don't Allow).
    case ask
    /// This iPhone sees the Mac's folders without asking.
    case allow
    /// This iPhone shows only the folders it showed before (open workspaces, recent folders).
    case deny

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: String(localized: "Ask")
        case .allow: String(localized: "Allow")
        case .deny: String(localized: "Don't Allow")
        }
    }

    /// The line under the choice on a Mac's page.
    public var detail: String {
        switch self {
        case .ask: String(localized: "Asks the first time you browse this Mac's folders.")
        case .allow: String(localized: "Browse and open any folder cmux can open on this Mac.")
        case .deny: String(localized: "Only the folders of open workspaces and recent folders.")
        }
    }
}

/// Each Mac's ``MacFolderChoice`` on this iPhone, and whether every Mac is allowed up front.
@MainActor
@Observable
public final class MacFolderAccess {
    public static let shared = MacFolderAccess()

    /// `[macID: choice]`, only Macs with a choice of their own.
    public static let choicesKey = "cmuxMobile.settings.macFolderAccess"
    /// Onboarding's (and Settings') "Access all folders on your Macs": a Mac never chosen for is
    /// allowed without asking.
    public static let allMacsKey = "cmuxMobile.settings.macFolderAccess.allMacs"

    /// Each Mac's explicit choice; a Mac missing here follows ``allowsAllMacs``.
    public private(set) var choices: [String: MacFolderChoice]
    /// Every Mac with no choice of its own is allowed, without the alert.
    public private(set) var allowsAllMacs: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var listeners: [@MainActor (_ macID: String?, _ choice: MacFolderChoice) -> Void] = []

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        #if DEBUG
        // UI tests start from a phone that never answered (`-cmux-mobile-reset-folder-access`).
        if defaults === UserDefaults.standard, ProcessInfo.processInfo.arguments.contains("-cmux-mobile-reset-folder-access") {
            defaults.removeObject(forKey: Self.choicesKey)
            defaults.removeObject(forKey: Self.allMacsKey)
        }
        #endif
        let raw = defaults.dictionary(forKey: Self.choicesKey) as? [String: String] ?? [:]
        choices = raw.compactMapValues(MacFolderChoice.init(rawValue:))
        allowsAllMacs = defaults.bool(forKey: Self.allMacsKey)
    }

    /// The choice that applies to a Mac now: its own, else Allow when every Mac is allowed up
    /// front, else Ask. No Mac (nil or empty) never shows folders: Don't Allow.
    public func choice(for macID: String?) -> MacFolderChoice {
        guard let macID, !macID.isEmpty else { return .deny }
        return choices[macID] ?? (allowsAllMacs ? .allow : .ask)
    }

    /// Whether the Mac's choice is its own (not the up-front default).
    public func hasOwnChoice(_ macID: String) -> Bool { choices[macID] != nil }

    /// Sets a Mac's own choice (Ask too: a Mac set to Ask asks even while every Mac is allowed).
    public func setChoice(_ choice: MacFolderChoice, for macID: String) {
        guard !macID.isEmpty else { return }
        let before = self.choice(for: macID)
        choices[macID] = choice
        save()
        let after = self.choice(for: macID)
        if before != after { for listener in listeners { listener(macID, after) } }
    }

    /// The person answered "Allow “cmux” to see folders on “<Mac>”?": Allow or Don't Allow is the
    /// Mac's choice from now on. Returns whether the flow goes on to the folders.
    @discardableResult
    public func answer(allow: Bool, for macID: String) -> Bool {
        setChoice(allow ? .allow : .deny, for: macID)
        return allow
    }

    /// Allows (or stops allowing) every Mac that has no choice of its own, without asking.
    public func setAllowsAllMacs(_ on: Bool) {
        guard on != allowsAllMacs else { return }
        allowsAllMacs = on
        if on { defaults.set(true, forKey: Self.allMacsKey) } else { defaults.removeObject(forKey: Self.allMacsKey) }
        for listener in listeners { listener(nil, on ? .allow : .ask) }
    }

    /// Hears every later change: a Mac's id and its new choice, or nil when the up-front default
    /// changed (every Mac without its own choice moved to the given choice).
    public func onChoiceChanged(_ listener: @escaping @MainActor (_ macID: String?, _ choice: MacFolderChoice) -> Void) {
        listeners.append(listener)
    }

    /// A Mac removed from the account (here or on another device): its choice goes.
    public func forget(macID: String) {
        guard choices.removeValue(forKey: macID) != nil else { return }
        save()
    }

    /// Signed out, or removed from every Mac: every choice and the up-front Allow go.
    public func forgetAll() {
        choices = [:]
        allowsAllMacs = false
        defaults.removeObject(forKey: Self.allMacsKey)
        save()
    }

    private func save() {
        if choices.isEmpty {
            defaults.removeObject(forKey: Self.choicesKey)
        } else {
            defaults.set(choices.mapValues(\.rawValue), forKey: Self.choicesKey)
        }
    }
}
