#if os(iOS)
import CmuxMobileDesign
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxMobileArtifacts
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// Browser tabs this iPhone shows in its own web view instead of mirroring the
/// Mac's page. Settings → Browser → Open New Pages places every tab of every Mac
/// (`BrowserPagePlacement`), the ones open before too, and places them again when it
/// changes. A tab the person put somewhere themselves (Open on iPhone or Mirror from
/// <Mac> on its menu, or a page they browsed on the phone) stays where they put it, on
/// this device, across workspace visits and launches, until the tab closes. It is view
/// state, like the last opened tab: the Mac and its other viewers never see it.
@MainActor
@Observable
public final class NativeBrowserTabs {
    public static let shared = NativeBrowserTabs(disk: .database(NativeBrowserTabsDisk.standardURL, olderIn: .standard, pace: .seconds(2)))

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
    @ObservationIgnored var entries: BrowserTabPages
    @ObservationIgnored private var models: [String: BrowserTabModel] = [:]
    /// The `localhost` ports each tab opened: they stay forwarded until the tab
    /// mirrors or closes (a sign-in round trip through another site comes back).
    @ObservationIgnored private var tabPorts: [String: Set<UInt16>] = [:]
    /// A change of Open New Pages is placing every tab: ports are cleaned up once, after.
    @ObservationIgnored private var placingAll = false
    /// Port cleanups run (tests: a change of the choice cleans up once, not once per tab).
    @ObservationIgnored var portCleanups = 0
    /// Where they are kept between launches, with the placed tabs and the Macs listed
    /// (written by `NativeBrowserTabs+Saving`).
    @ObservationIgnored let disk: NativeBrowserTabsDisk
    /// A write is under way or the pace after one runs.
    @ObservationIgnored var saving: Task<Void, Never>?
    /// Writes begun (tests: a list that changes nothing writes nothing).
    @ObservationIgnored var writes = 0
    /// Forwards a tab's `localhost:<port>` page to its Mac's loopback (nil: those
    /// pages stay on the Mac).
    @ObservationIgnored public var forwarder: LocalhostForwarder?
    /// Whether a Mac serves `localhost` (its `version` says `localhost-forward-v1`); nil
    /// while it is not known yet (the Mac's link has not answered since launch).
    @ObservationIgnored public var macForwardsLocalhost: @MainActor (_ macID: String?) -> Bool? = { _ in false }
    /// Whether a tab of the Mac `macID` can show its Mac's page now (linked, so it mirrors).
    @ObservationIgnored public var mirrorAvailable: @MainActor (_ macID: String?) -> Bool = { _ in false }
    public static let forwardCapability = "localhost-forward-v1"
    /// Reads a Mac's files (`file:///…/report.html` and everything it loads) over its link's
    /// `file-preview` service, for a tab that shows them on this iPhone (nil: such pages stay on the Mac).
    @ObservationIgnored public var macFiles: (any MacFileReading)?
    /// Settings → Browser → Open New Pages, read when a tab is placed. A change places every
    /// tab again (``preferenceChanged()``), but the ones the person put somewhere themselves.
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
    /// The sites each Mac's sign-in was decided for this launch (brought, or not to be): a site is asked
    /// about once, not on every navigation.
    @ObservationIgnored private var settledSites: [String: Set<String>] = [:]
    /// How long a page's later navigation waits for the Mac (hostd's own limit for the app is 5 s).
    static let laterSignInLimit: Duration = .seconds(3)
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

    /// Tabs placed under ``placedUnder``: the rule does not place them again (a Mac's page that
    /// moves to another kind of site stays where it is) until Open New Pages changes.
    @ObservationIgnored var placed: PlacedBrowserTabs
    /// The Open New Pages choice ``placed`` was placed under (nil: a build before it was kept,
    /// whose tabs open before a Mac's first list stayed mirrored whatever the choice).
    @ObservationIgnored var placedUnder: BrowserOpenDefault?
    @ObservationIgnored var placedUnderUnsaved = false
    /// Where the person put a tab themselves: Open on iPhone (or a page they browsed on the
    /// phone) and Mirror from <Mac>. The rule never moves those. Kept under the tab's resource
    /// key too, so the tab keeps it when its Mac restarts and lists it under a new surface id.
    @ObservationIgnored var chosen: ChosenBrowserTabs
    /// Macs this iPhone has listed tabs of.
    @ObservationIgnored var seededMacs: Set<String>
    /// The Macs listed since the last write took them.
    @ObservationIgnored var unsavedMacs: Set<String> = []
    /// What an older build kept in the preferences is still there: it goes once the database holds it.
    @ObservationIgnored var clearsOlder: Bool
    /// Each Mac's browser tabs as it listed them last, with their addresses: what a change of
    /// Open New Pages places again.
    @ObservationIgnored private var macTabs: [String: [String: URL?]] = [:]
    /// Each listed tab's resource key (``resourcePrefix``), by tab key.
    @ObservationIgnored private var resourceKeys: [String: String] = [:]
    @ObservationIgnored private var settingObserver: (any NSObjectProtocol)?
    /// 10,000 tabs: about 1.5 MB of the database and 2 MB of memory when full, a few KB for a
    /// Mac with a few dozen tabs.
    static let placedCap = 20_000
    /// The last placement the rule made per tab key (the tab's notice, the DEBUG receipt).
    @ObservationIgnored public private(set) var lastPlacement: [String: BrowserPagePlacement] = [:]

    /// A store kept for this run only (demos, and tests that never relaunch). The app's is ``shared``.
    public static func unsaved(signIns: MacSignIns = .shared) -> NativeBrowserTabs {
        NativeBrowserTabs(disk: .unsaved, signIns: signIns)
    }

    init(disk: NativeBrowserTabsDisk, signIns: MacSignIns = .shared, placedCap: Int = NativeBrowserTabs.placedCap) {
        self.disk = disk
        self.signIns = signIns
        let loaded = disk.load()
        entries = BrowserTabPages(loaded.saved.entries)
        nativeKeys = Set(loaded.saved.entries.keys)
        placed = PlacedBrowserTabs(loaded.saved.placed, cap: placedCap)
        placedUnder = loaded.saved.placedUnder
        var chosen = ChosenBrowserTabs(loaded.saved.chosen)
        if loaded.saved.placedUnder == nil {
            // A build before choices were kept: a page the person browsed on the phone is theirs.
            // Any other page follows Open New Pages from now on.
            for (key, entry) in loaded.saved.entries where entry.browsed { chosen[key] = .phone }
        }
        self.chosen = chosen
        seededMacs = loaded.saved.seededMacs
        clearsOlder = loaded.unsaved || loaded.leftover
        // A Mac's choice changed (another page's alert, Settings): its pages waiting on the alert
        // go on with it.
        signIns.onChoiceChanged { [weak self] macID, choice in self?.signInChoiceChanged(macID: macID, choice: choice) }
        if loaded.unsaved {
            // From where an older build kept it: every row is written, then the older copy goes.
            setAllUnsaved()
            setNeedsSave()
        } else if loaded.leftover {
            clearsOlder = false
            disk.clearOlder()
        }
        // Settings → Browser writes the choice to the preferences: the tabs follow it at once. Before
        // anything was placed this launch or the last, the first list or tab places them.
        settingObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.placedUnder != nil else { return }
                self.preferenceChanged()
            }
        }
    }

    // MARK: Placement of new pages (Settings → Browser → Open New Pages)

    /// Whether the tab was placed under the Open New Pages choice of now.
    func isPlaced(tab: String, macID: String?) -> Bool {
        placed.contains(Self.key(tab: tab, macID: macID))
    }

    /// The rule's answer for a page of the Mac `macID` (nothing changes).
    public func placement(for url: URL?, macID: String?) -> BrowserPagePlacement {
        var decision = BrowserPagePlacement.decide(url, preference: preference(), forwardsLocalhost: canForward(macID: macID))
        // A Mac this iPhone can't read files from: its HTML file stays mirrored.
        if decision.target == .phone, url.map(BrowserPagePlacement.isMacPageFile) == true, macFiles == nil {
            decision = BrowserPagePlacement(.stream, .macOnly)
        }
        return decision
    }

    /// Open New Pages changed (Settings → Browser): every tab the Macs list is placed again
    /// under the new choice, at once, but the ones the person put somewhere themselves. Tabs of
    /// a Mac not listed this launch are placed when it lists them. Nothing when it is the
    /// choice the tabs were placed under.
    public func preferenceChanged() {
        let now = preference()
        guard placedUnder != now else { return }
        if let before = placedUnder {
            log.info("browser placement: Open New Pages \(before.rawValue, privacy: .public) -> \(now.rawValue, privacy: .public), placing every tab again")
        }
        placedUnder = now
        placedUnderUnsaved = true
        placed.removeAll { key in chosen[key] != nil }
        // Every tab moves first; the forwarded ports are cleaned up once for them all.
        placingAll = true
        for (macID, tabs) in macTabs {
            for (tab, url) in tabs { place(tab: tab, macID: macID, url: url) }
        }
        placingAll = false
        retainPorts()
        setNeedsSave()
    }

    /// A browser tab, as it appears (opened on this iPhone, or listed by its Mac): shown where
    /// the rule says, once per Open New Pages choice. A tab the person put somewhere stays there.
    /// Returns the rule's placement (nil: placed already, or the person's choice decides).
    /// `load`: make its web view now (the tab is on screen), else when it is first shown.
    @discardableResult
    public func place(tab: String, macID: String?, url: URL?, load: Bool = false) -> BrowserPagePlacement? {
        preferenceChanged()
        let key = Self.key(tab: tab, macID: macID)
        // A tab opened here before its Mac lists it: a change of the choice places it too.
        if let macID, !macID.isEmpty, macTabs[macID]?[tab] == nil { macTabs[macID, default: [:]][tab] = .some(url) }
        guard !placed.contains(key) else { return nil }
        placed.mark(key)
        defer { setNeedsSave() }
        if let target = chosen[key] {
            // Theirs (a choice the tab kept across its Mac's restart lands here): where they put it.
            switch target {
            case .stream: backToMirrorByRule(key)
            case .phone where !nativeKeys.contains(key):
                let start = url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
                entries[key] = Entry(url: start?.absoluteString, handOff: start == nil ? nil : true)
                nativeKeys.insert(key)
            case .phone: break
            }
            return nil
        }
        let decision = placement(for: url, macID: macID)
        lastPlacement[key] = decision
        guard decision.target == .phone else {
            // On the phone by the choice before (the person never browsed there): the Mac's page.
            backToMirrorByRule(key)
            return decision
        }
        // Automatic's pick, not the person's: a page that can't load here goes back to the Mac's.
        let byRule: Bool? = preference() == .automatic ? true : nil
        guard !nativeKeys.contains(key) else {
            // Already here and no page has shown yet: a failure follows the choice of now (Always
            // on iPhone keeps the page and says why), not the one it was placed under.
            if entries[key]?.byRule == true, byRule == nil { entries[key]?.byRule = nil }
            return decision
        }
        let start = url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
        entries[key] = Entry(url: start?.absoluteString, byRule: byRule, handOff: start == nil ? nil : true)
        nativeKeys.insert(key)
        if load { open(tab: tab, macID: macID, at: url, byRule: byRule, trigger: .allowedOnIPhone) }
        return decision
    }

    /// A page the rule had on the phone goes back to the Mac's. Its web view goes too: when the
    /// rule or the person brings the tab back, the page opens fresh at the Mac's address of then
    /// (and its Mac's sign-in may come with it), never the old page or a stopped load.
    private func backToMirrorByRule(_ key: String) {
        guard nativeKeys.contains(key) else { return }
        entries.removeValue(forKey: key)
        nativeKeys.remove(key)
        models.removeValue(forKey: key)?.pause()
        retainPorts()
    }

    /// The person put the tab where it is now: Open New Pages leaves it there.
    private func choose(_ target: BrowserPagePlacement.Target, key: String) {
        chosen[key] = target
        if let resource = resourceKeys[key] { chosen[resource] = target }
        placed.mark(key)
        setNeedsSave()
    }

    /// One Mac's browser tabs as it lists them now, each placed by the rule once per Open New
    /// Pages choice, the ones open before this iPhone first listed the Mac too. Returns the tabs
    /// placed on the phone.
    ///
    /// `resources`: each tab's `tab_` resource id, which outlives the Mac's restarts. The
    /// Mac gives every tab a new surface id (`s<N>`) each time it starts and restores its
    /// tabs: a tab whose resource id the person chose a place for keeps that choice.
    @discardableResult
    public func listed(macID: String, browserTabs: [(id: String, url: URL?)], resources: [String: String] = [:]) -> [String] {
        preferenceChanged()
        if seededMacs.insert(macID).inserted { unsavedMacs.insert(macID) }
        // A Mac's list can come in pieces (the Workspaces list reads fifty tabs at a time): the
        // tabs a change of the choice places again are every tab it listed.
        var known = macTabs[macID] ?? [:]
        var onPhone: [String] = []
        // A list that changes nothing leaves nothing to write.
        defer { setNeedsSave() }
        for tab in browserTabs {
            let key = Self.key(tab: tab.id, macID: macID)
            known[tab.id] = .some(tab.url)
            if let resource = resources[tab.id].flatMap({ $0.isEmpty ? nil : Self.key(tab: Self.resourcePrefix + $0, macID: macID) }) {
                resourceKeys[key] = resource
                // The same tab under a new surface id (its Mac restarted): the person's choice comes with it.
                if chosen[key] == nil, let carried = chosen[resource] {
                    chosen[key] = carried
                } else if let own = chosen[key], chosen[resource] == nil {
                    // Chosen before its resource id was known (an older Mac, or before choices were kept).
                    chosen[resource] = own
                }
            }
            if placed.stillPlaced(key) { continue }
            if place(tab: tab.id, macID: macID, url: tab.url)?.target == .phone { onPhone.append(tab.id) }
        }
        macTabs[macID] = known
        return onPhone
    }

    /// A tab's resource id among the chosen tabs (never a tab id: those are `s<N>` or `pending-…`).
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
            return .macOnly(detail: String(localized: "Update cmux on the Mac to open its localhost pages on this \(CmuxMobileDevice.name). The mirrored page can show it now."))
        }
        // One port, one Mac: the port forwards to another Mac whose tab on this iPhone
        // still shows it (a tab that was refused the port never holds it).
        let owner = forwarder?.forwardsElsewhere(port, than: macID) == true
        let shownThere = nativeKeys.contains { other in
            other != key && Self.macID(ofKey: other) != macID && models[other]?.problem == nil
                && entries[other]?.url.flatMap(URL.init(string:)).flatMap(PhoneReach.port) == port
        }
        if owner && shownThere {
            return .macOnly(detail: String(localized: "Another Mac's tab on this \(CmuxMobileDevice.name) shows localhost:\(port). Mirror this one, or close that tab first."))
        }
        return .forwarded
    }

    /// Readies `url`'s port on this iPhone, forwarded to the Mac of the tab `key`
    /// (`macFilePage`: a Mac file's page names it, `LocalhostForwarder.forward`).
    private func forward(_ url: URL, key: String, macFilePage: Bool = false) async -> BrowserTabModel.LoopbackForward {
        guard case .forwarded = loopbackPolicy(url, key: key), let forwarder, let port = PhoneReach.port(url) else {
            return loopbackPolicy(url, key: key)
        }
        do throws(LocalhostForwarder.Failure) {
            try await forwarder.forward(port: port, macID: Self.macID(ofKey: key), macFilePage: macFilePage)
            // The tab closed or mirrored while the port was starting: nothing keeps it.
            guard nativeKeys.contains(key) else {
                retainPorts()
                return .forwarded
            }
            tabPorts[key, default: []].insert(port)
            return .forwarded
        } catch .portInUse {
            return .macOnly(detail: String(localized: "Another app on this \(CmuxMobileDevice.name) uses port \(port), so the mirrored page has to show it."))
        } catch {
            return .macOnly(detail: nil)
        }
    }

    /// Stops forwarding ports no tab on this iPhone shows any more.
    private func retainPorts() {
        guard let forwarder, !placingAll else { return }
        portCleanups += 1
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
        // The person's Open on iPhone: theirs from now on.
        if trigger == .openOnIPhone { choose(.phone, key: key) }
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
        settledSites[macID, default: []].insert(Self.host(url))
        guard let data = await siteData(macID, tab, url.absoluteString, trigger), !Task.isCancelled else { return }
        guard let handOff = SiteDataHandOff.decode(data)?.bounded(pageURL: url) else {
            log.info("sign-in from mac \(macID, privacy: .private(mask: .hash)): nothing usable came")
            return
        }
        settledSites[macID, default: []].insert(handOff.site)
        await handOff.apply(to: model.webView) { !Task.isCancelled }
        log.info("sign-in from mac \(macID, privacy: .private(mask: .hash)): \(handOff.cookies.count, privacy: .public) cookies, \(handOff.localStorage.count, privacy: .public) origins set")
    }

    /// The Mac's sign-in for a site the page goes to after its first load: a link to another signed-in
    /// site, or a sign-in's hop through its provider. Only for a Mac on Always Allow ("Pages from this Mac
    /// open signed in, without asking"); Ask and Allow cover the first page alone. A site this iPhone
    /// already holds cookies of is the phone's own business: nothing of the Mac's replaces them here.
    private func laterSignIn(_ model: BrowserTabModel, key: String, url: URL) -> (@MainActor () async -> Void)? {
        guard let macID = Self.macID(ofKey: key), let siteData, Self.handsOver(url), signIns.choice(for: macID) == .always,
              macHandsSiteData(macID), macHasSiteDataSwitch(macID) else { return nil }
        let host = Self.host(url)
        guard settledSites[macID]?.contains(where: { SiteDataHandOff.on(host, site: $0) }) != true else { return nil }
        let tab = Self.tab(ofKey: key)
        return { [weak self, weak model] in
            guard let self, let model else { return }
            self.settledSites[macID, default: []].insert(host)
            let stored = await model.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            guard !stored.contains(where: { SiteDataHandOff.on(host, site: $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }) else { return }
            let data = await FirstOf.value(within: Self.laterSignInLimit) { await siteData(macID, tab, url.absoluteString, .allowedOnIPhone) }
            // The person may have changed the Mac's choice while it answered.
            guard self.signIns.choice(for: macID) == .always,
                  let handOff = data.flatMap(SiteDataHandOff.decode)?.bounded(pageURL: url) else { return }
            self.settledSites[macID, default: []].insert(handOff.site)
            await handOff.apply(to: model.webView)
            log.info("later sign-in from mac \(macID, privacy: .private(mask: .hash)): \(handOff.cookies.count, privacy: .public) cookies set")
        }
    }

    private static func host(_ url: URL) -> String { url.host(percentEncoded: false)?.lowercased() ?? "" }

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
        settledSites[macID] = nil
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
        // The person's Mirror from <Mac>: theirs from now on.
        choose(.stream, key: key)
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
        for (macID, listed) in macTabs where listed.keys.contains(where: { !tabs.contains($0) }) {
            macTabs[macID] = listed.filter { tabs.contains($0.key) }
        }
        // A choice for a tab that closed goes; one by resource id stays for the tab's next surface id.
        for key in Array(chosen.all.keys) where !Self.tab(ofKey: key).hasPrefix(Self.resourcePrefix) && !tabs.contains(Self.tab(ofKey: key)) {
            chosen.removeValue(forKey: key)
            resourceKeys[key] = nil
        }
        setNeedsSave()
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
        for key in placed.seen.keys.filter({ $0.hasSuffix(old) && Self.tab(ofKey: $0) == old }) {
            placed.move(key, to: key.replacingOccurrences(of: old, with: new, options: [.anchored, .backwards]))
        }
        for (macID, tabs) in macTabs {
            if let url = tabs[old] {
                macTabs[macID]?[old] = nil
                macTabs[macID]?[new] = .some(url)
            }
        }
        for key in chosen.all.keys.filter({ $0.hasSuffix(old) && Self.tab(ofKey: $0) == old }) {
            chosen[key.replacingOccurrences(of: old, with: new, options: [.anchored, .backwards])] = chosen.removeValue(forKey: key)
        }
        setNeedsSave()
    }

    private func forget(_ key: String) {
        if chosen.removeValue(forKey: key) != nil { resourceKeys[key] = nil }
        models.removeValue(forKey: key)?.pause()
        nativeKeys.remove(key)
        if entries.removeValue(forKey: key) != nil { setNeedsSave() }
        retainPorts()
    }

    private func makeModel(key: String, url: URL?, trigger: SiteDataTrigger) -> BrowserTabModel {
        // A Mac's pages keep their web data in that Mac's own store (`MacSignIns`).
        let store = Self.macID(ofKey: key).map { signIns.dataStore(for: $0) }
        let model = BrowserTabModel(url: nil, guardsMacAddresses: true, dataStore: store,
                                    macFiles: macFiles.map { (reader: $0, macID: Self.macID(ofKey: key)) })
        observe(model, key: key)
        models[key] = model
        if let url { startLoad(model, key: key, url: url, trigger: trigger) }
        return model
    }

    private func observe(_ model: BrowserTabModel, key: String) {
        model.urlChanged = { [weak self] url in self?.remember(url, for: key) }
        model.bringSignIn = { [weak self, weak model] url in model.flatMap { self?.laterSignIn($0, key: key, url: url) } }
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
        // A Mac file's page that names the Mac's `localhost:<port>` (its dev server's pictures, its
        // API): the ports forward before the page asks, as an address the tab opened would.
        model.macFiles?.loopbackPorts = { [weak self] ports in
            guard let self else { return }
            for port in ports.sorted() {
                guard let url = URL(string: "http://localhost:\(port)/") else { continue }
                _ = await self.forward(url, key: key, macFilePage: true)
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

    /// The person browsed on the phone's page: the page is theirs, and Open New Pages leaves it here.
    private func noteBrowsed(_ key: String) {
        guard var entry = entries[key], !entry.browsed else { return }
        entry.browsed = true
        entries[key] = entry
        choose(.phone, key: key)
    }
}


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
