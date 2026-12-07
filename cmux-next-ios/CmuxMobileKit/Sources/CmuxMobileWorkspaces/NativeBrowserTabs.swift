#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// Browser tabs this iPhone shows in its own web view instead of mirroring the
/// Mac's page ("Open on iPhone" in the tab's page menu). The choice is per tab and
/// stays on this device (across workspace visits and launches) until the person
/// picks "Mirror from <Mac>" or the tab closes. It is view state, like the last
/// opened tab, not a setting: the Mac and its other viewers never see it.
@MainActor
@Observable
public final class NativeBrowserTabs {
    public static let shared = NativeBrowserTabs(disk: .file(NativeBrowserTabsDisk.standardURL, olderIn: .standard))

    /// What is kept per tab: where the phone's page is, and whether the person
    /// browsed there (typed an address, followed a link, went back or forward).
    /// Going back to the mirror carries the phone's address only then: a redirect
    /// the phone's page took by itself (a mobile site, a sign-in page for a phone
    /// with no session) must never move the Mac's signed-in page.
    struct Entry: Codable, Equatable, Sendable {
        var url: String?
        var browsed = false
        /// Put here by Automatic (Settings → Browser → Open New Pages), not by the person,
        /// and no page has shown here yet: a page that can't load here goes back to the
        /// Mac's page. Nil: the person's choice (Open on iPhone, Always on iPhone), a page
        /// that loaded, or an entry saved before this was kept.
        var byRule: Bool?
        /// The page is its Mac's address and has not loaded here yet: when it first loads, the
        /// Mac's sign-in for its site may come with it (`MacSignIns`). Nil once decided.
        var handOff: Bool?
    }

    /// The tabs shown on the phone: the one observed state (a page or toolbar
    /// re-renders when a tab flips; where the page is changes nothing they show).
    private var nativeKeys: Set<String>
    @ObservationIgnored private var entries: [String: Entry]
    @ObservationIgnored private var models: [String: BrowserTabModel] = [:]
    /// The `localhost` ports each tab opened: they stay forwarded until the tab
    /// mirrors or closes (a sign-in round trip through another site comes back).
    @ObservationIgnored private var tabPorts: [String: Set<UInt16>] = [:]
    /// Where they are kept between launches, with the placed tabs and the Macs listed.
    @ObservationIgnored private let disk: NativeBrowserTabsDisk
    /// Forwards a tab's `localhost:<port>` page to its Mac's loopback (nil: those
    /// pages stay on the Mac).
    @ObservationIgnored public var forwarder: LocalhostForwarder?
    /// Whether a Mac serves `localhost` (its `version` says `localhost-forward-v1`); nil
    /// while it is not known yet (the Mac's link has not answered since launch).
    @ObservationIgnored public var macForwardsLocalhost: @MainActor (_ macID: String?) -> Bool? = { _ in false }
    /// Whether a tab of the Mac `macID` can show its Mac's page now (linked, so it mirrors).
    @ObservationIgnored public var mirrorAvailable: @MainActor (_ macID: String?) -> Bool = { _ in false }
    public static let forwardCapability = "localhost-forward-v1"
    /// Reads an HTML file on a Mac (`file:///…/report.html`) over its link's `file-preview`
    /// service, for a tab that shows it on this iPhone (nil: such pages stay on the Mac).
    @ObservationIgnored public var readMacHTML: (@MainActor (_ url: URL, _ macID: String?) async throws -> String)?
    /// Settings → Browser → Open New Pages, read when a new tab appears.
    @ObservationIgnored public var preference: @MainActor () -> BrowserOpenDefault = { BrowserOpenDefault.current() }

    // MARK: Sign-ins from the Mac (`site-data`, PROTOCOL.md)

    /// Each Mac's choice (Ask, Always Allow, Never Allow) and each Mac's pages' data store.
    @ObservationIgnored public let signIns: MacSignIns
    /// The Mac's one-shot hand-off of a tab's cookies and site storage for `url`'s site: its frame,
    /// or nil (not linked, refused, nothing sent). Asked only after the person allowed it.
    @ObservationIgnored public var siteData: (@MainActor (_ macID: String, _ tab: String, _ url: String, _ trigger: SiteDataTrigger) async -> Data?)?
    /// Whether a Mac hands over sign-ins now (its `version` lists `site-data-handoff-v1`: the
    /// person turned it on on that Mac).
    @ObservationIgnored public var macHandsSiteData: @MainActor (_ macID: String?) -> Bool = { _ in false }
    /// Whether a Mac has the switch at all (`site-data-switch-v1`): with it and without
    /// ``macHandsSiteData``, the switch is off on that Mac, and the page says so once.
    @ObservationIgnored public var macHasSiteDataSwitch: @MainActor (_ macID: String?) -> Bool = { _ in false }
    /// The Mac's name for the switch-off line.
    @ObservationIgnored public var macName: @MainActor (_ macID: String) -> String = { _ in String(localized: "the Mac") }
    /// Macs whose switch-off line this launch already said.
    @ObservationIgnored private var saidSwitchOff: Set<String> = []
    public static let siteDataCapability = "site-data-handoff-v1"
    public static let siteDataSwitchCapability = "site-data-switch-v1"

    /// Why the phone asks a Mac for a tab's sign-in (`site-data`'s `trigger`).
    public enum SiteDataTrigger: String, Sendable {
        /// The person's Open on iPhone, after they allowed it (every Mac with the hand-off reads it).
        case openOnIPhone = "open_on_iphone"
        /// A page the Open New Pages rule put on the phone, after the person allowed it (their
        /// Allow in its alert, or Always Allow for that Mac).
        case allowedOnIPhone = "allowed_on_iphone"
    }

    /// Tabs whose first placement was decided (or that were already open when this iPhone
    /// first saw their Mac): the rule never moves them again. Each with the turn it was last
    /// listed or decided in: past `placedCap`, the ones not seen for longest go.
    ///
    /// They went oldest first at 2,000, which is 1,000 tabs (a tab is kept under its tab id and
    /// under its resource id). A Mac with more open browser tabs than that had tabs dropped that
    /// were still open, and each was placed again the next time it was listed, which dropped
    /// another: no end to it, and a write of the whole list each time (`NativeBrowserTabsDisk`).
    /// A tab a Mac still lists is seen at each list, so it is the last to go.
    @ObservationIgnored private var placedSeen: [String: UInt64]
    @ObservationIgnored private var placedTurn: UInt64
    /// Macs this iPhone has listed tabs of; their tabs open before that stay as they were.
    @ObservationIgnored private var seededMacs: Set<String>
    /// A Mac's first lists can come in pieces: tabs listed this soon after its first list
    /// were open before too.
    @ObservationIgnored private var seedingUntil: [String: ContinuousClock.Instant] = [:]
    /// 10,000 tabs: about 1.2 MB of the file and 2 MB of memory when full, a few KB for a Mac
    /// with a few dozen tabs.
    static let placedCap = 20_000
    @ObservationIgnored private let placedCap: Int
    @ObservationIgnored public var seedWindow: Duration = .seconds(10)
    /// The last placement the rule made per tab key (the tab's notice, the DEBUG receipt).
    @ObservationIgnored public private(set) var lastPlacement: [String: BrowserPagePlacement] = [:]

    /// Kept in `defaults`, each change written at once (tests, demos). The app's is ``shared``.
    public convenience init(defaults: UserDefaults = .standard, signIns: MacSignIns = .shared) {
        self.init(disk: .defaults(defaults), signIns: signIns)
    }

    init(disk: NativeBrowserTabsDisk, signIns: MacSignIns = .shared, placedCap: Int = NativeBrowserTabs.placedCap) {
        self.disk = disk
        self.signIns = signIns
        self.placedCap = placedCap
        let loaded = disk.load()
        entries = loaded.saved.entries
        nativeKeys = Set(entries.keys)
        var seen: [String: UInt64] = [:]
        seen.reserveCapacity(loaded.saved.placed.count)
        for (turn, key) in loaded.saved.placed.enumerated() { seen[key] = UInt64(turn) + 1 }
        placedSeen = seen
        placedTurn = UInt64(loaded.saved.placed.count)
        seededMacs = Set(loaded.saved.seededMacs)
        // A Mac's choice changed (another page's alert, Settings): its pages waiting on the alert
        // go on with it.
        signIns.onChoiceChanged { [weak self] macID, choice in self?.signInChoiceChanged(macID: macID, choice: choice) }
        if loaded.unsaved { setNeedsSave() }
    }

    // MARK: Placement of new pages (Settings → Browser → Open New Pages)

    /// Whether the tab's first placement was already decided.
    func isPlaced(tab: String, macID: String?) -> Bool {
        placedSeen[Self.key(tab: tab, macID: macID)] != nil
    }

    /// The rule's answer for a page of the Mac `macID` (nothing changes).
    public func placement(for url: URL?, macID: String?) -> BrowserPagePlacement {
        var decision = BrowserPagePlacement.decide(url, preference: preference(), forwardsLocalhost: canForward(macID: macID))
        // A Mac this iPhone can't read files from: its HTML file stays mirrored.
        if decision.target == .phone, url.map(BrowserPagePlacement.isMacHTMLFile) == true, readMacHTML == nil {
            decision = BrowserPagePlacement(.stream, .macOnly)
        }
        return decision
    }

    /// A browser tab that just opened (on this iPhone, or listed new by its Mac): shown
    /// where the rule says, once. A tab already placed keeps the person's choice.
    /// `load`: make its web view now (the tab is on screen), else when it is first shown.
    @discardableResult
    public func place(tab: String, macID: String?, url: URL?, load: Bool = false) -> BrowserPagePlacement? {
        let key = Self.key(tab: tab, macID: macID)
        guard placedSeen[key] == nil else { return nil }
        markPlaced(key)
        setNeedsSave()
        let decision = placement(for: url, macID: macID)
        lastPlacement[key] = decision
        guard decision.target == .phone, !nativeKeys.contains(key) else { return decision }
        // Automatic's pick, not the person's: a page that can't load here goes back to the Mac's.
        let byRule: Bool? = preference() == .automatic ? true : nil
        let start = url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
        entries[key] = Entry(url: start?.absoluteString, byRule: byRule, handOff: start == nil ? nil : true)
        nativeKeys.insert(key)
        setNeedsSave()
        if load { open(tab: tab, macID: macID, at: url, byRule: byRule, trigger: .allowedOnIPhone) }
        return decision
    }

    /// A tab the person sent where it is on purpose: the rule leaves it there.
    public func keepWhereItIs(tab: String, macID: String?) {
        let key = Self.key(tab: tab, macID: macID)
        guard placedSeen[key] == nil else { return }
        markPlaced(key)
        setNeedsSave()
    }

    /// One Mac's browser tabs as it lists them now. The first list of a Mac this iPhone
    /// never listed only notes its tabs (they were open before: they stay as they are);
    /// a tab new after that is placed by the rule. Returns the tabs placed on the phone.
    ///
    /// `resources`: each tab's `tab_` resource id, which outlives the Mac's restarts. The
    /// Mac gives every tab a new surface id (`s<N>`) each time it starts and restores its
    /// tabs, so after an update every tab was listed as new and the rule placed it again
    /// (I61: a restored tab on a dead `127.0.0.1:8791` dev server opened on the phone). A tab
    /// whose resource id was listed before is that same tab: it stays as it was (mirrored).
    @discardableResult
    public func listed(macID: String, browserTabs: [(id: String, url: URL?)], resources: [String: String] = [:]) -> [String] {
        let now = ContinuousClock.now
        let first = !seededMacs.contains(macID)
        if first {
            seededMacs.insert(macID)
            seedingUntil[macID] = now.advanced(by: seedWindow)
        }
        let seeding = first || seedingUntil[macID].map { now < $0 } ?? false
        var onPhone: [String] = []
        // A Mac listed for the first time is kept too, whatever it lists.
        var changed = first
        for tab in browserTabs {
            let key = Self.key(tab: tab.id, macID: macID)
            let resource = resources[tab.id].flatMap { $0.isEmpty ? nil : Self.key(tab: Self.resourcePrefix + $0, macID: macID) }
            if stillPlaced(key) {
                // Placed before its resource id was known (an older Mac, or before this was kept).
                if let resource, !stillPlaced(resource) {
                    markPlaced(resource)
                    changed = true
                }
                continue
            }
            // The same tab under a new surface id: the Mac restarted and restored it.
            if let resource, stillPlaced(resource) {
                markPlaced(key)
                changed = true
                continue
            }
            if let resource {
                markPlaced(resource)
                changed = true
            }
            if seeding {
                markPlaced(key)
                changed = true
                continue
            }
            if place(tab: tab.id, macID: macID, url: tab.url)?.target == .phone { onPhone.append(tab.id) }
        }
        if changed { setNeedsSave() }
        return onPhone
    }

    private func markPlaced(_ key: String) {
        placedTurn += 1
        placedSeen[key] = placedTurn
        guard placedSeen.count > placedCap else { return }
        // A tenth at a time, so a full list is sorted once per that many new tabs.
        let gone = placedSeen.sorted { $0.value < $1.value }.prefix(placedSeen.count - placedCap + placedCap / 10)
        for (key, _) in gone { placedSeen[key] = nil }
    }

    /// Whether `key` was placed, noting that a Mac lists it now: it is not the one to go.
    private func stillPlaced(_ key: String) -> Bool {
        guard placedSeen[key] != nil else { return false }
        placedTurn += 1
        placedSeen[key] = placedTurn
        return true
    }

    /// A tab's resource id in the placed list (never a tab id: those are `s<N>` or `pending-…`).
    static let resourcePrefix = "resource:"

    static func key(tab: String, macID: String?) -> String {
        guard let macID, !macID.isEmpty else { return tab }
        return "\(macID)\u{1}\(tab)"
    }

    static func tab(ofKey key: String) -> String {
        key.split(separator: "\u{1}", maxSplits: 1).last.map(String.init) ?? key
    }

    static func macID(ofKey key: String) -> String? {
        let pieces = key.split(separator: "\u{1}", maxSplits: 1)
        return pieces.count == 2 ? String(pieces[0]) : nil
    }

    /// Whether a Mac's `localhost` pages can open on this iPhone.
    func canForward(macID: String?) -> Bool {
        forwarder != nil && macForwardsLocalhost(macID) == true
    }

    /// Whether `url` (a Mac `localhost:<port>` page) may load in the tab `key`.
    private func loopbackPolicy(_ url: URL, key: String) -> BrowserTabModel.LoopbackForward {
        let macID = Self.macID(ofKey: key)
        guard forwarder != nil, let port = PhoneReach.port(url) else { return .macOnly(detail: nil) }
        // Not known yet (a page restored at launch, before the Mac's link answered): it tries,
        // and the Mac's host answers for itself.
        guard macForwardsLocalhost(macID) != false else {
            return .macOnly(detail: String(localized: "Update cmux on the Mac to open its localhost pages on this iPhone. The mirrored page can show it now."))
        }
        // One port, one Mac: the port forwards to another Mac whose tab on this iPhone
        // still shows it (a tab that was refused the port never holds it).
        let owner = forwarder?.forwardsElsewhere(port, than: macID) == true
        let shownThere = nativeKeys.contains { other in
            other != key && Self.macID(ofKey: other) != macID && models[other]?.problem == nil
                && entries[other]?.url.flatMap(URL.init(string:)).flatMap(PhoneReach.port) == port
        }
        if owner && shownThere {
            return .macOnly(detail: String(localized: "Another Mac's tab on this iPhone shows localhost:\(port). Mirror this one, or close that tab first."))
        }
        return .forwarded
    }

    /// Readies `url`'s port on this iPhone, forwarded to the Mac of the tab `key`.
    private func forward(_ url: URL, key: String) async -> BrowserTabModel.LoopbackForward {
        guard case .forwarded = loopbackPolicy(url, key: key), let forwarder, let port = PhoneReach.port(url) else {
            return loopbackPolicy(url, key: key)
        }
        do throws(LocalhostForwarder.Failure) {
            try await forwarder.forward(port: port, macID: Self.macID(ofKey: key))
            // The tab closed or mirrored while the port was starting: nothing keeps it.
            guard nativeKeys.contains(key) else {
                retainPorts()
                return .forwarded
            }
            tabPorts[key, default: []].insert(port)
            return .forwarded
        } catch .portInUse {
            return .macOnly(detail: String(localized: "Another app on this iPhone uses port \(port), so the mirrored page has to show it."))
        } catch {
            return .macOnly(detail: nil)
        }
    }

    /// Stops forwarding ports no tab on this iPhone shows any more.
    private func retainPorts() {
        guard let forwarder else { return }
        tabPorts = tabPorts.filter { nativeKeys.contains($0.key) }
        let shown = nativeKeys.compactMap { entries[$0]?.url.flatMap(URL.init(string:)).flatMap(PhoneReach.port) }
        forwarder.retain(ports: Set(shown).union(tabPorts.values.joined()))
    }

    public func isNative(tab: String, macID: String?) -> Bool {
        nativeKeys.contains(Self.key(tab: tab, macID: macID))
    }

    /// The phone's page of a tab shown on this iPhone (nil: the tab is mirrored).
    public func model(tab: String, macID: String?) -> BrowserTabModel? {
        let key = Self.key(tab: tab, macID: macID)
        guard nativeKeys.contains(key) else { return nil }
        if let model = models[key] { return model }
        // Shown on the phone before this launch: the page opens where it was (a page the rule
        // placed and that never loaded here still brings the Mac's sign-in when allowed).
        return makeModel(key: key, url: entries[key]?.url.flatMap(URL.init(string:)), trigger: .allowedOnIPhone)
    }

    /// Shows the tab on this iPhone at the Mac's current address (`byRule`: Automatic put it here).
    /// `trigger`: the person's Open on iPhone, or the Open New Pages rule.
    @discardableResult
    func open(tab: String, macID: String?, at url: URL?, byRule: Bool? = nil, trigger: SiteDataTrigger = .openOnIPhone) -> BrowserTabModel {
        let key = Self.key(tab: tab, macID: macID)
        let start = url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
        entries[key] = Entry(url: start?.absoluteString, byRule: byRule, handOff: start == nil ? nil : true)
        nativeKeys.insert(key)
        setNeedsSave()
        if let model = models[key] {
            // Back on the phone after mirroring: the page follows the Mac, keeping
            // the phone's own history behind it.
            model.clearProblem()
            if let start {
                // Loaded again even when already there when the Mac's sign-in may come with it.
                if model.url != start || mayBringSignIn(key: key, url: start, trigger: trigger) {
                    startLoad(model, key: key, url: start, trigger: trigger)
                } else {
                    settleHandOff(key)
                }
            }
            return model
        }
        return makeModel(key: key, url: start, trigger: trigger)
    }

    /// Whether a page of the tab `key` at `url` would ask for, or bring, its Mac's sign-in. A page
    /// the Open New Pages rule placed needs a Mac that takes `allowed_on_iphone` (one that lists
    /// `site-data-switch-v1`); a Mac with only the hand-off answers the person's Open on iPhone.
    private func mayBringSignIn(key: String, url: URL, trigger: SiteDataTrigger) -> Bool {
        guard let macID = Self.macID(ofKey: key), siteData != nil, Self.handsOver(url) else { return false }
        guard trigger == .openOnIPhone || macHasSiteDataSwitch(macID) else { return false }
        return macHandsSiteData(macID) && signIns.choice(for: macID) != .never
    }

    /// An http(s) page: the only kind the Mac's hand-off covers.
    static func handsOver(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return false }
        return url.host(percentEncoded: false)?.isEmpty == false
    }

    /// Loads the tab's page. Its first load from the Mac's address asks for the Mac's sign-in
    /// first when the Mac hands sign-ins over (the person's Mac choice: ask, always, never).
    private func startLoad(_ model: BrowserTabModel, key: String, url: URL, trigger: SiteDataTrigger) {
        guard entries[key]?.handOff == true, let macID = Self.macID(ofKey: key), Self.handsOver(url) else {
            settleHandOff(key)
            model.load(url)
            return
        }
        guard mayBringSignIn(key: key, url: url, trigger: trigger) else {
            settleHandOff(key)
            // The Mac has the switch and it is off: one plain line, once per Mac this launch,
            // unless the person said Never for that Mac.
            if !macHandsSiteData(macID), macHasSiteDataSwitch(macID), signIns.choice(for: macID) != .never,
               saidSwitchOff.insert(macID).inserted {
                model.signInNotice = Self.switchOffNotice(macName: macName(macID))
            }
            model.load(url)
            return
        }
        let tab = Self.tab(ofKey: key)
        model.load(url) { [weak self, weak model] in
            guard let self, let model else { return }
            await self.bringSignIn(model: model, key: key, macID: macID, tab: tab, url: url, trigger: trigger)
        }
    }

    /// The line for a Mac whose Share Cookies and Site Data on iPhone switch is off.
    static func switchOffNotice(macName: String) -> String {
        String(localized: "Sign-ins stay on \(macName). To bring them here, turn on Share Cookies and Site Data on iPhone in cmux Settings > Mobile on that Mac.")
    }

    /// Asks the person when the Mac's choice is Ask, then sets the Mac's sign-in in the tab's
    /// data store. Returns when the page may load (with or without it).
    private func bringSignIn(model: BrowserTabModel, key: String, macID: String, tab: String, url: URL, trigger: SiteDataTrigger) async {
        let allowed: Bool
        switch signIns.choice(for: macID) {
        case .always: allowed = true
        case .never: allowed = false
        case .ask:
            let site = Self.siteLabel(url)
            switch await model.askSignIn(site: site, macID: macID) {
            case .answered(let answer):
                let (transfers, removal) = signIns.answer(answer, for: macID)
                // Don't Allow removes what the Mac brought before; the page loads after that.
                await removal?.value
                log.info("sign-in from mac \(macID, privacy: .private(mask: .hash)): \(answer.rawValue, privacy: .public)")
                allowed = transfers
            case .decided(let choice):
                allowed = choice == .always
            case .cancelled:
                return
            }
        }
        guard !Task.isCancelled else { return }
        settleHandOff(key)
        guard allowed, let siteData else { return }
        guard let data = await siteData(macID, tab, url.absoluteString, trigger), !Task.isCancelled else { return }
        guard let handOff = SiteDataHandOff.decode(data)?.bounded(pageURL: url) else {
            log.info("sign-in from mac \(macID, privacy: .private(mask: .hash)): nothing usable came")
            return
        }
        await handOff.apply(to: model.webView) { !Task.isCancelled }
        log.info("sign-in from mac \(macID, privacy: .private(mask: .hash)): \(handOff.cookies.count, privacy: .public) cookies, \(handOff.localStorage.count, privacy: .public) origins set")
    }

    /// The page's site as the alert names it: its host without `www.`.
    static func siteLabel(_ url: URL) -> String {
        let host = url.host(percentEncoded: false)?.lowercased() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The tab's first load from the Mac is decided: later loads never ask.
    private func settleHandOff(_ key: String) {
        guard entries[key]?.handOff != nil else { return }
        entries[key]?.handOff = nil
        setNeedsSave()
    }

    /// A Mac's choice changed elsewhere: its pages waiting on the alert go on with it.
    private func signInChoiceChanged(macID: String, choice: MacSignInTransfer) {
        guard choice != .ask else { return }
        for model in models.values where model.signInPrompt?.macID == macID {
            model.finishSignInPrompt(.decided(choice))
        }
    }

    /// Back to the mirror. Returns the address the Mac should go to: the phone's
    /// page (or the address the phone could not show) when the person browsed,
    /// else nil (the Mac's page stays as it is).
    func close(tab: String, macID: String?) -> URL? {
        let key = Self.key(tab: tab, macID: macID)
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        nativeKeys.remove(key)
        setNeedsSave()
        let model = models[key]
        // Read before pausing: stopping a load puts the web view back on the last page.
        let now = model?.problem?.url ?? model?.url ?? entry.url.flatMap(URL.init(string:))
        // The web view stays for the next "Open on iPhone" (its history and scroll),
        // but stops playing or loading behind the mirror.
        model?.pause()
        retainPorts()
        guard entry.browsed, let now, now.absoluteString != "about:blank" else { return nil }
        return now
    }

    /// The tab closed (or its workspace did): its phone page goes.
    func drop(tab: String, macID: String?) {
        forget(Self.key(tab: tab, macID: macID))
    }

    /// The tabs the Macs list now: pages of tabs closed elsewhere (on the Mac, by
    /// another viewer) go, with their web views.
    public func retain(tabs: Set<String>) {
        for key in Array(nativeKeys) where !tabs.contains(Self.tab(ofKey: key)) { forget(key) }
    }

    /// A new workspace's placeholder tab became the Mac's real tab.
    public func rename(tab old: String, to new: String) {
        guard old != new else { return }
        for key in Array(nativeKeys) where Self.tab(ofKey: key) == old {
            let next = key.replacingOccurrences(of: old, with: new, options: [.anchored, .backwards])
            entries[next] = entries.removeValue(forKey: key)
            models[next] = models.removeValue(forKey: key)
            tabPorts[next] = tabPorts.removeValue(forKey: key)
            nativeKeys.remove(key)
            nativeKeys.insert(next)
            if let model = models[next] { observe(model, key: next) }
        }
        for (key, turn) in placedSeen.filter({ Self.tab(ofKey: $0.key) == old }) {
            placedSeen[key] = nil
            placedSeen[key.replacingOccurrences(of: old, with: new, options: [.anchored, .backwards])] = turn
        }
        setNeedsSave()
    }

    private func forget(_ key: String) {
        models.removeValue(forKey: key)?.pause()
        nativeKeys.remove(key)
        if entries.removeValue(forKey: key) != nil { setNeedsSave() }
        retainPorts()
    }

    private func makeModel(key: String, url: URL?, trigger: SiteDataTrigger) -> BrowserTabModel {
        // A Mac's pages keep their web data in that Mac's own store (`MacSignIns`).
        let store = Self.macID(ofKey: key).map { signIns.dataStore(for: $0) }
        let model = BrowserTabModel(url: nil, guardsMacAddresses: true, dataStore: store)
        observe(model, key: key)
        models[key] = model
        if let url { startLoad(model, key: key, url: url, trigger: trigger) }
        return model
    }

    private func observe(_ model: BrowserTabModel, key: String) {
        model.urlChanged = { [weak self] url in self?.remember(url, for: key) }
        model.personNavigated = { [weak self] in self?.noteBrowsed(key) }
        model.loopbackPolicy = { [weak self] url in
            self?.loopbackPolicy(url, key: key) ?? .macOnly(detail: nil)
        }
        model.forwardLoopback = { [weak self] url in
            await self?.forward(url, key: key) ?? .macOnly(detail: nil)
        }
        model.loopbackIsOpen = { [weak self] url in
            guard let self, let port = PhoneReach.port(url) else { return false }
            return self.forwarder?.ports.contains(port) == true
        }
        model.loopbackRefusal = { [weak self] url in
            guard let forwarder = self?.forwarder, let port = PhoneReach.port(url), let refusal = forwarder.refusals[port] else { return nil }
            return (refusal, forwarder.serversDown.contains(port))
        }
        model.cantLoadHere = { [weak self] in self?.backToMirror(key) ?? false }
        model.pageShown = { [weak self] in self?.noteShown(key) }
        if readMacHTML != nil {
            let macID = Self.macID(ofKey: key)
            model.readMacHTML = { [weak self] url in
                guard let read = self?.readMacHTML else { throw MacHTMLUnavailable() }
                return try await read(url, macID)
            }
        }
    }

    private func remember(_ url: URL, for key: String) {
        guard var entry = entries[key], entry.url != url.absoluteString else { return }
        entry.url = url.absoluteString
        entries[key] = entry
        setNeedsSave()
        retainPorts()
    }

    /// A page Automatic put here that can't load here (its Mac's dev server isn't running,
    /// the Mac doesn't forward it, this iPhone can't reach the host): the tab shows its Mac's
    /// page, as the Mac shows it, instead of a card about the phone. Not for a page the
    /// person put here or browsed to, and not with no link (nothing to mirror).
    private func backToMirror(_ key: String) -> Bool {
        guard let entry = entries[key], entry.byRule == true, !entry.browsed,
              mirrorAvailable(Self.macID(ofKey: key)) else { return false }
        // task-owner: the failure is heard inside a load (a page's first show builds its model):
        // the tab switches after this turn, once.
        Task { @MainActor [weak self] in
            guard let self, self.entries[key]?.byRule == true, self.entries[key]?.browsed == false else { return }
            log.info("browser placement \(Self.tab(ofKey: key), privacy: .public): the page can't load on the phone, mirrored")
            self.entries.removeValue(forKey: key)
            self.nativeKeys.remove(key)
            self.setNeedsSave()
            // It never showed a page here: no history or scroll to keep for a later Open on iPhone.
            self.models.removeValue(forKey: key)?.pause()
            self.lastPlacement[key] = BrowserPagePlacement(.stream, self.lastPlacement[key]?.reason ?? .publicPage)
            self.retainPorts()
        }
        return true
    }

    /// A page showed here: from now on it is the phone's page (its failures say why).
    private func noteShown(_ key: String) {
        guard entries[key]?.byRule != nil else { return }
        entries[key]?.byRule = nil
        setNeedsSave()
    }

    private func noteBrowsed(_ key: String) {
        guard var entry = entries[key], !entry.browsed else { return }
        entry.browsed = true
        entries[key] = entry
        setNeedsSave()
    }

    // MARK: Saving

    /// A write is under way or the pace after one runs.
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// Something changed since the last write began.
    @ObservationIgnored private var unsaved = false
    /// The wait between two writes: ``saveSoon()`` ends it.
    @ObservationIgnored private var paceWait: Task<Void, Never>?
    @ObservationIgnored private var hurry = false
    /// Writes begun (tests: a list that changes nothing writes nothing).
    @ObservationIgnored private(set) var writes = 0

    /// Something kept between launches changed. With a pace, the first change is written at
    /// once, off the main thread, and the changes of the next `pace` in one write after it: a
    /// scroll through a Mac's workspaces that lists hundreds of tabs new to this iPhone is a
    /// write every `pace`, not one per tab.
    private func setNeedsSave() {
        guard let pace = disk.pace else {
            writes += 1
            _ = disk.save(snapshot.saved)
            return
        }
        unsaved = true
        guard saving == nil else { return }
        // task-owner: the one writer, so an earlier write never lands over a later one. It ends
        // when a pace passes with nothing new.
        saving = Task { @MainActor [weak self] in
            while let self, self.unsaved {
                self.unsaved = false
                self.writes += 1
                let now = self.snapshot
                let save = self.disk.save
                await Task.detached(priority: .utility) { _ = save(now.saved) }.value
                guard !self.hurry else { continue }
                let wait = Task { _ = try? await Task.sleep(for: pace) }
                self.paceWait = wait
                await wait.value
                self.paceWait = nil
            }
            self?.saving = nil
            self?.hurry = false
        }
    }

    private var snapshot: NativeBrowserTabsDisk.Snapshot {
        NativeBrowserTabsDisk.Snapshot(entries: entries, placedSeen: placedSeen, seededMacs: seededMacs)
    }

    /// The app goes to the background: what is not written yet is written now, not after the pace.
    public func saveSoon() {
        guard saving != nil else { return }
        hurry = true
        paceWait?.cancel()
    }

    /// Returns when the file holds every change made so far (tests).
    func saved() async {
        saveSoon()
        await saving?.value
    }
}

/// No link reads the Mac's files now.
struct MacHTMLUnavailable: Error {}

/// Where an address points, seen from this iPhone: a Mac page's `localhost` is
/// the Mac itself (the phone would load its own), and a tailnet or LAN host may
/// answer the Mac but not the phone.
enum PhoneReach: Equatable {
    /// The phone opens it like any web address.
    case web
    /// A private or tailnet host: the phone tries, and says why when it can't reach it.
    case privateNetwork
    /// A page of the Mac's own browser (`file:`, `view-source:`): only the mirror can show it.
    case macOnly
    /// A web page on the Mac's loopback (`localhost:<port>`): forwarded to the Mac when
    /// it serves `localhost`, else only the mirror can show it.
    case macLoopback

    /// The loopback port of a `localhost` page.
    static func port(_ url: URL) -> UInt16? {
        guard PhoneReach(url) == .macLoopback else { return nil }
        if let port = url.port { return port == 0 ? nil : UInt16(exactly: port) }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }

    static let macSchemes: Set<String> = ["file", "view-source", "chrome", "chrome-extension", "devtools"]

    init(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased() else { self = .web; return }
        // Pages of the Mac's own browser. Other schemes (mailto:, tel:, an app's
        // link) are for this iPhone: the page hands them to iOS.
        guard ["http", "https"].contains(scheme) else {
            self = Self.macSchemes.contains(scheme) ? .macOnly : .web
            return
        }
        guard let raw = url.host(percentEncoded: false)?.lowercased(), !raw.isEmpty else { self = .web; return }
        let host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // What this iPhone can listen on for the Mac: `localhost`, `127.0.0.1`, `[::1]`.
        if host == "localhost" || host == "127.0.0.1" || host == "::1" {
            self = .macLoopback
            return
        }
        // Other loopback names and addresses: only the Mac's browser opens them.
        if host.hasSuffix(".localhost") || host == "0.0.0.0" || host.hasPrefix("127.") {
            self = .macOnly
            return
        }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4, host.split(separator: ".").count == 4 {
            let (a, b) = (octets[0], octets[1])
            let isPrivate = a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                || (a == 100 && (64...127).contains(b)) || (a == 169 && b == 254)
            self = isPrivate ? .privateNetwork : .web
            return
        }
        if host.contains(":") {
            self = host.hasPrefix("fd") || host.hasPrefix("fc") || host.hasPrefix("fe80") ? .privateNetwork : .web
            return
        }
        let privateSuffixes = [".ts.net", ".local", ".internal", ".lan", ".home.arpa", ".corp", ".intranet"]
        if !host.contains(".") || privateSuffixes.contains(where: host.hasSuffix) {
            self = .privateNetwork
            return
        }
        self = .web
    }
}
#endif
