import Foundation
import Observation
#if os(iOS)
import CryptoKit
import WebKit
#endif

/// Settings → Browser → Sign-ins from Macs: whether a Mac's browser page that opens in this
/// iPhone's own browser may bring that Mac's sign-in for the page's site, the cookies and site
/// storage the Mac's browser tab holds for it (the Mac's `site-data` hand-off, PROTOCOL.md). One
/// choice per Mac, by its device id (Aziz, 2026-12-04: per machine, not per site). A Mac never
/// chosen for asks.
public enum MacSignInTransfer: String, CaseIterable, Identifiable, Sendable, Codable {
    /// Each page from this Mac asks first: Allow (this page), Always Allow, Don't Allow.
    case ask
    /// Every page from this Mac brings its sign-in without asking.
    case always
    /// No page from this Mac brings its sign-in, and what it brought before is removed.
    case never

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: String(localized: "Ask")
        case .always: String(localized: "Always Allow")
        case .never: String(localized: "Never Allow")
        }
    }

    /// The line under the choice on a Mac's page.
    public var detail: String {
        switch self {
        case .ask: String(localized: "Each page from this Mac asks before it brings your sign-in.")
        case .always: String(localized: "Pages from this Mac open signed in, without asking.")
        case .never: String(localized: "Pages from this Mac open without its sign-ins. What it brought over is removed.")
        }
    }

    /// A Mac never chosen for.
    public static let fallback: MacSignInTransfer = .ask
}

/// The person's answer in a page's "Use your sign-in from …?" alert.
public enum MacSignInAnswer: String, Sendable, CaseIterable {
    /// This page only; the Mac stays on Ask.
    case allow
    /// This page and every later one from this Mac (the Mac's choice becomes Always Allow).
    case alwaysAllow
    /// Not this page, nor any later one from this Mac (Never Allow); what it brought is removed.
    case dontAllow

    /// Whether the page brings the Mac's sign-in.
    public var transfers: Bool { self != .dontAllow }

    /// The Mac's choice after this answer.
    public func choice(after current: MacSignInTransfer) -> MacSignInTransfer {
        switch self {
        case .allow: current
        case .alwaysAllow: .always
        case .dontAllow: .never
        }
    }
}

/// Each Mac's choice (``MacSignInTransfer``), and on the iPhone the web data each Mac's pages keep
/// here. Every page a Mac's browser tab opens in this iPhone's own browser uses that Mac's own data
/// store (`WKWebsiteDataStore(forIdentifier:)`): a sign-in one Mac handed over is only ever seen by
/// that Mac's pages, and removing it (Never Allow, Remove Sign-ins, the Mac removed from the
/// account, signing out) empties exactly that store. Nothing here goes back to any Mac.
@MainActor
@Observable
public final class MacSignIns {
    public static let shared = MacSignIns()

    /// `[macID: choice]`, only Macs not on ``MacSignInTransfer/fallback``.
    public static let choicesKey = "cmuxMobile.settings.macSignIns"
    /// The Macs whose pages made a data store here (removed with the Mac, or at sign-out).
    static let storedKey = "cmuxMobile.browser.macDataStores"

    /// Each Mac's choice; a Mac missing here asks.
    public private(set) var choices: [String: MacSignInTransfer]
    /// The Macs whose pages keep web data on this iPhone (Settings' Remove Sign-ins rows).
    public private(set) var storedMacs: Set<String>
    @ObservationIgnored private let defaults: UserDefaults
    /// Heard after a Mac's choice changes (a page waiting on its alert goes on with the new choice).
    @ObservationIgnored private var listeners: [@MainActor (_ macID: String, _ choice: MacSignInTransfer) -> Void] = []

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let raw = defaults.dictionary(forKey: Self.choicesKey) as? [String: String] ?? [:]
        choices = raw.compactMapValues(MacSignInTransfer.init(rawValue:)).filter { $0.value != .fallback }
        storedMacs = Set(defaults.stringArray(forKey: Self.storedKey) ?? [])
    }

    /// The Mac's choice (nil or empty: no Mac, which never hands anything over: Never).
    public func choice(for macID: String?) -> MacSignInTransfer {
        guard let macID, !macID.isEmpty else { return .never }
        return choices[macID] ?? .fallback
    }

    /// Sets a Mac's choice. Never Allow removes what that Mac's pages keep here; the returned task
    /// finishes once it is gone (nil for the other choices).
    @discardableResult
    public func setChoice(_ choice: MacSignInTransfer, for macID: String) -> Task<Void, Never>? {
        guard !macID.isEmpty else { return nil }
        let before = self.choice(for: macID)
        if choice == .fallback { choices.removeValue(forKey: macID) } else { choices[macID] = choice }
        saveChoices()
        if before != choice { for listener in listeners { listener(macID, choice) } }
        guard choice == .never else { return nil }
        // task-owner: the removal Never Allow asks for; callers that must see it gone await it.
        return Task { await self.removeData(for: macID) }
    }

    /// The person answered a page's alert: the Mac's choice follows it. Returns whether the page
    /// brings the Mac's sign-in, and the removal Don't Allow started (nil otherwise).
    public func answer(_ answer: MacSignInAnswer, for macID: String) -> (transfers: Bool, removal: Task<Void, Never>?) {
        let removal = setChoice(answer.choice(after: choice(for: macID)), for: macID)
        return (answer.transfers, removal)
    }

    /// Hears every later change of a Mac's choice.
    public func onChoiceChanged(_ listener: @escaping @MainActor (_ macID: String, _ choice: MacSignInTransfer) -> Void) {
        listeners.append(listener)
    }

    /// A Mac removed from the account (here or on another device): its choice and its pages' data go.
    public func forget(macID: String) async {
        if choices.removeValue(forKey: macID) != nil { saveChoices() }
        await removeData(for: macID, deleteStore: true)
    }

    /// Signed out: every Mac's choice and every Mac's pages' data go.
    public func forgetAll() async {
        choices = [:]
        saveChoices()
        await removeAllData(deleteStores: true)
    }

    private func saveChoices() {
        if choices.isEmpty {
            defaults.removeObject(forKey: Self.choicesKey)
        } else {
            defaults.set(choices.mapValues(\.rawValue), forKey: Self.choicesKey)
        }
    }

    private func saveStored() {
        if storedMacs.isEmpty {
            defaults.removeObject(forKey: Self.storedKey)
        } else {
            defaults.set(storedMacs.sorted(), forKey: Self.storedKey)
        }
    }

    #if os(iOS)
    /// The data store every page of the Mac `macID` uses on this iPhone. Its identifier comes from
    /// the Mac's id, so it is the same store after a relaunch with nothing else saved.
    public func dataStore(for macID: String) -> WKWebsiteDataStore {
        if storedMacs.insert(macID).inserted { saveStored() }
        return WKWebsiteDataStore(forIdentifier: Self.storeIdentifier(macID))
    }

    /// The store's identifier: a name-based UUID (version 5 layout) of the Mac's id.
    public nonisolated static func storeIdentifier(_ macID: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("cmux.mobile.mac-pages\u{0}\(macID)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Removes the cookies and site data the Mac's pages keep here (Remove Sign-ins, Never Allow).
    /// Pages open now keep their web views; their next load has nothing of the Mac's.
    public func removeData(for macID: String) async {
        await removeData(for: macID, deleteStore: false)
    }

    /// Removes every Mac's pages' data (Settings → Browser → Remove All Sign-ins).
    public func removeAllData() async {
        await removeAllData(deleteStores: false)
    }

    private func removeData(for macID: String, deleteStore: Bool) async {
        guard storedMacs.contains(macID) else { return }
        let identifier = Self.storeIdentifier(macID)
        let store = WKWebsiteDataStore(forIdentifier: identifier)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        guard deleteStore else { return }
        // Refused while a page still uses it; the data is gone either way.
        try? await WKWebsiteDataStore.remove(forIdentifier: identifier)
        storedMacs.remove(macID)
        saveStored()
    }

    private func removeAllData(deleteStores: Bool) async {
        for macID in storedMacs.sorted() { await removeData(for: macID, deleteStore: deleteStores) }
        guard deleteStores else { return }
        // Stores whose Mac this iPhone no longer lists (a reinstall keeps WebKit's data): only Macs'
        // pages make identified stores in this app.
        for identifier in await WKWebsiteDataStore.allDataStoreIdentifiers {
            let store = WKWebsiteDataStore(forIdentifier: identifier)
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            try? await WKWebsiteDataStore.remove(forIdentifier: identifier)
        }
    }
    #else
    public func removeData(for macID: String) async {}
    public func removeAllData() async {}
    private func removeData(for macID: String, deleteStore: Bool) async {}
    private func removeAllData(deleteStores: Bool) async {}
    #endif
}
