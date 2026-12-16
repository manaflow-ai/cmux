import Foundation
import Observation

/// Settings → Folders on Macs: whether this iPhone shows the folders on a Mac (every folder the
/// Mac's cmux app can read, through the Mac's `folders` service, PROTOCOL.md). One choice per Mac,
/// by its device id, as the browser's Sign-ins from Macs (Aziz, 2026-12-04). Every Mac is allowed
/// by default (T99, Aziz, 2026-12-15: "the default for folder access on ios should be full to make
/// the experience super seamless and frictionless"): a Mac with no choice of its own follows Allow
/// All Macs (``allowsAllMacs``), which is on until the person turns it off. Only then does a Mac
/// never chosen for show the note the first time a flow needs its folders ("“cmux” Can See Folders
/// on “<Mac>”", one OK button that goes on to the folders: T45). A Mac's own choice (Allow, Ask
/// First, Don't Allow) always comes first. The choice here is the phone's half: each Mac also
/// records the grant for this phone itself, and the Mac's own switch (Let iPhones Browse Folders)
/// can stop every phone. An Allow here is the person's standing consent: a Mac that lost the grant
/// (its switch turned off and on, the phone paired again) gets it again without a note; Don't
/// Allow, a choice made in Settings, takes it back on the Mac too.
public enum MacFolderChoice: String, CaseIterable, Identifiable, Sendable, Codable {
    /// This iPhone sees the Mac's folders without asking (the default, T99).
    case allow
    /// Ask First: the next flow that needs this Mac's folders shows the first-use note, then the
    /// folders. Saved as `askFirst`: a Mac saved as `ask` was set to the old "Default" (the note,
    /// before T99), so it reads as no choice of its own and follows the new default.
    case ask = "askFirst"
    /// This iPhone shows only the folders it showed before (open workspaces, recent folders).
    case deny

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .allow: String(localized: "Allow", bundle: .module)
        case .ask: String(localized: "Ask First", bundle: .module)
        case .deny: String(localized: "Don't Allow", bundle: .module)
        }
    }

    /// The line under the choice on a Mac's page.
    public var detail: String {
        switch self {
        case .allow: String(localized: "Browse and open any folder cmux can open on this Mac.", bundle: .module)
        case .ask: String(localized: "Shows a note the first time you browse this Mac's folders, then opens them.", bundle: .module)
        case .deny: String(localized: "Only the folders of open workspaces and recent folders.", bundle: .module)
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
    /// A Mac's "Default" as saved before T99 (``init(defaults:)`` reads it once).
    static let legacyAskValue = "ask"
    /// Settings' (and onboarding's) Allow All Macs: a Mac never chosen for is allowed without
    /// asking. Missing means on (T99): only the person turning it off saves `false`, so a phone
    /// that never chose (every phone before T99, whose off was a missing key) gets full access.
    public static let allMacsKey = "cmuxMobile.settings.macFolderAccess.allMacs"

    /// Each Mac's explicit choice; a Mac missing here follows ``allowsAllMacs``.
    public private(set) var choices: [String: MacFolderChoice]
    /// Every Mac with no choice of its own is allowed, without the alert. On by default (T99).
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
        // Before T99 a Mac's "Default" was saved as `ask`: the note. It was narrower than the rest
        // only while Allow All Macs was saved on, so there it stays Ask First; otherwise it meant the
        // default and now follows the new one.
        let legacyAsk = defaults.bool(forKey: Self.allMacsKey) ? MacFolderChoice.ask : nil
        choices = raw.compactMapValues { $0 == Self.legacyAskValue ? legacyAsk : MacFolderChoice(rawValue: $0) }
        // Nothing saved is the default, on. Anything saved reads as UserDefaults reads a Bool, so a
        // launch argument's `NO` (a string) turns it off as a saved `false` does.
        allowsAllMacs = defaults.object(forKey: Self.allMacsKey) == nil || defaults.bool(forKey: Self.allMacsKey)
        if raw.values.contains(Self.legacyAskValue) { save() }
    }

    /// The choice that applies to a Mac now: its own, else Allow while Allow All Macs is on (the
    /// default), else Ask First. No Mac (nil or empty) has no folders to show: Don't Allow.
    public func choice(for macID: String?) -> MacFolderChoice {
        guard let macID, !macID.isEmpty else { return .deny }
        return choices[macID] ?? (allowsAllMacs ? .allow : .ask)
    }

    /// Whether the Mac's choice is its own (not the up-front default).
    public func hasOwnChoice(_ macID: String) -> Bool { choices[macID] != nil }

    /// Sets a Mac's own choice (Ask First too: a Mac set to Ask First shows the note even while
    /// every Mac is allowed).
    public func setChoice(_ choice: MacFolderChoice, for macID: String) {
        guard !macID.isEmpty else { return }
        let before = self.choice(for: macID)
        choices[macID] = choice
        save()
        let after = self.choice(for: macID)
        if before != after { for listener in listeners { listener(macID, after) } }
    }

    /// Allows (or stops allowing) every Mac that has no choice of its own, without asking. Off is
    /// the person's own choice and is saved; on is the default and saves nothing.
    public func setAllowsAllMacs(_ on: Bool) {
        guard on != allowsAllMacs else { return }
        allowsAllMacs = on
        if on { defaults.removeObject(forKey: Self.allMacsKey) } else { defaults.set(false, forKey: Self.allMacsKey) }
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

    /// Signed out, or removed from every Mac: every choice goes, and Allow All Macs is back at its
    /// default (on).
    public func forgetAll() {
        choices = [:]
        allowsAllMacs = true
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
