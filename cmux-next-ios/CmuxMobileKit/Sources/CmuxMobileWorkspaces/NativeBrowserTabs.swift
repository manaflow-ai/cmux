#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import Foundation
import Observation
import UIKit

/// Browser tabs this iPhone shows in its own web view instead of mirroring the
/// Mac's page ("Open on iPhone" in the tab's page menu). The choice is per tab and
/// stays on this device (across workspace visits and launches) until the person
/// picks "Mirror from <Mac>" or the tab closes. It is view state, like the last
/// opened tab, not a setting: the Mac and its other viewers never see it.
@MainActor
@Observable
public final class NativeBrowserTabs {
    public static let shared = NativeBrowserTabs()

    /// What is kept per tab: where the phone's page is, and whether the person
    /// browsed there (typed an address, followed a link, went back or forward).
    /// Going back to the mirror carries the phone's address only then: a redirect
    /// the phone's page took by itself (a mobile site, a sign-in page for a phone
    /// with no session) must never move the Mac's signed-in page.
    struct Entry: Codable, Equatable {
        var url: String?
        var browsed = false
    }

    /// The tabs shown on the phone: the one observed state (a page or toolbar
    /// re-renders when a tab flips; where the page is changes nothing they show).
    private var nativeKeys: Set<String>
    @ObservationIgnored private var entries: [String: Entry]
    /// Maximum live browser tab models (and their WKWebViews) held at once.
    public static let modelCap = 8
    /// Maximum paused (mirrored-back) browser models retained for instant return.
    static let pausedModelCap = 2
    @ObservationIgnored private var models: [String: BrowserTabModel] = [:]
    @ObservationIgnored private var lastUsed: [String: UInt64] = [:]
    @ObservationIgnored private var useClock: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var memoryObserver: NSObjectProtocol?
    var liveModelCount: Int { models.count }
    /// The forwarding targets each tab opened; they stay live until the tab mirrors or closes.
    @ObservationIgnored private var tabTargets: [String: Set<LocalhostForwarder.Target>] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    private static let storeIDPrefix = "cmuxMobile.browser.nativeStore."
    static let defaultsKey = "cmuxMobile.browser.nativeTabs"
    /// Forwards a tab's `localhost:<port>` page to its Mac's loopback (nil: those
    /// pages stay on the Mac).
    @ObservationIgnored public var forwarder: LocalhostForwarder?
    /// Whether a Mac serves `localhost` (its `version` says `localhost-forward-v1`).
    @ObservationIgnored public var macForwardsLocalhost: @MainActor (_ macID: String?) -> Bool = { _ in false }
    public static let forwardCapability = "localhost-forward-v1"
    /// Whether a Mac's localhost service can resolve and connect to named private hosts.
    @ObservationIgnored public var macForwardsPrivateHost: @MainActor (_ macID: String?) -> Bool = { _ in false }
    public static let privateHostForwardCapability = "localhost-hosts-v1"
    /// The owner's Cloud machine a tab's `localhost` pages run on (its key), reached
    /// through the tab's Mac (`localhost` with `machine`); nil: the Mac itself.
    @ObservationIgnored public var machineOfTab: @MainActor (_ key: String) -> String? = { _ in nil }
    /// Whether a Mac forwards to its owner's Cloud machines (`version` says `localhost-machine-v1`).
    @ObservationIgnored public var macForwardsMachines: @MainActor (_ macID: String?) -> Bool = { _ in false }
    public static let machineForwardCapability = "localhost-machine-v1"
    /// The Mac's hand-off of a tab's site data on Open on iPhone (`site-data`): its
    /// frame for (Mac, tab key, address), or nil. Nil: pages open signed out.
    @ObservationIgnored public var siteData: (@MainActor (_ macID: String?, _ tab: String, _ url: String) async -> Data?)?
    /// Whether a Mac hands over sign-ins (its `version` says `site-data-handoff-v1`,
    /// listed only while the person turned it on on the Mac).
    @ObservationIgnored public var macHandsSiteData: @MainActor (_ macID: String?) -> Bool = { _ in false }
    public static let siteDataCapability = "site-data-handoff-v1"
    /// Reads an HTML file on a Mac (`file:///…/report.html`) over its link's `file-preview`
    /// service, for a tab that shows it on this iPhone (nil: such pages stay on the Mac).
    @ObservationIgnored public var readMacHTML: (@MainActor (_ url: URL, _ macID: String?) async throws -> String)?
    /// Settings → Browser → Open New Pages, read when a new tab appears.
    @ObservationIgnored public var preference: @MainActor () -> BrowserOpenDefault = { BrowserOpenDefault.current() }

    /// Tabs whose first placement was decided (or that were already open when this iPhone
    /// first saw their Mac): the rule never moves them again. Oldest first, capped.
    @ObservationIgnored private var placed: [String]
    @ObservationIgnored private var placedSet: Set<String>
    /// Macs this iPhone has listed tabs of; their tabs open before that stay as they were.
    @ObservationIgnored private var seededMacs: Set<String>
    /// A Mac's first lists can come in pieces: tabs listed this soon after its first list
    /// were open before too.
    @ObservationIgnored private var seedingUntil: [String: ContinuousClock.Instant] = [:]
    static let placedKey = "cmuxMobile.browser.placedTabs"
    static let seededKey = "cmuxMobile.browser.placedMacs"
    static let placedCap = 2000
    @ObservationIgnored public var seedWindow: Duration = .seconds(10)
    /// The last placement the rule made per tab key (the tab's notice, the DEBUG receipt).
    @ObservationIgnored public private(set) var lastPlacement: [String: BrowserPagePlacement] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = saved
        } else {
            entries = [:]
        }
        nativeKeys = Set(entries.keys)
        placed = defaults.stringArray(forKey: Self.placedKey) ?? []
        placedSet = Set(placed)
        seededMacs = Set(defaults.stringArray(forKey: Self.seededKey) ?? [])
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.trimInactive() }
        }
    }

    deinit {
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
    }

    // MARK: Placement of new pages (Settings → Browser → Open New Pages)

    /// Whether the tab's first placement was already decided.
    func isPlaced(tab: String, macID: String?) -> Bool {
        placedSet.contains(Self.key(tab: tab, macID: macID))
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
        guard !placedSet.contains(key) else { return nil }
        markPlaced(key)
        savePlaced()
        let decision = placement(for: url, macID: macID)
        lastPlacement[key] = decision
        guard decision.target == .phone, !nativeKeys.contains(key) else { return decision }
        if load {
            open(tab: tab, macID: macID, at: url)
        } else {
            let start = url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
            entries[key] = Entry(url: start?.absoluteString)
            nativeKeys.insert(key)
            save()
        }
        return decision
    }

    /// A tab the person sent where it is on purpose: the rule leaves it there.
    public func keepWhereItIs(tab: String, macID: String?) {
        let key = Self.key(tab: tab, macID: macID)
        guard !placedSet.contains(key) else { return }
        markPlaced(key)
        savePlaced()
    }

    /// One Mac's browser tabs as it lists them now. The first list of a Mac this iPhone
    /// never listed only notes its tabs (they were open before: they stay as they are);
    /// a tab new after that is placed by the rule. Returns the tabs placed on the phone.
    @discardableResult
    public func listed(macID: String, browserTabs: [(id: String, url: URL?)]) -> [String] {
        let now = ContinuousClock.now
        let first = !seededMacs.contains(macID)
        if first {
            seededMacs.insert(macID)
            seedingUntil[macID] = now.advanced(by: seedWindow)
            defaults.set(seededMacs.sorted(), forKey: Self.seededKey)
        }
        let seeding = first || seedingUntil[macID].map { now < $0 } ?? false
        var onPhone: [String] = []
        var changed = false
        for tab in browserTabs {
            let key = Self.key(tab: tab.id, macID: macID)
            guard !placedSet.contains(key) else { continue }
            if seeding {
                markPlaced(key)
                changed = true
                continue
            }
            if place(tab: tab.id, macID: macID, url: tab.url)?.target == .phone { onPhone.append(tab.id) }
        }
        if changed { savePlaced() }
        return onPhone
    }

    private func markPlaced(_ key: String) {
        placed.append(key)
        placedSet.insert(key)
        if placed.count > Self.placedCap {
            let gone = placed.prefix(placed.count - Self.placedCap)
            placedSet.subtract(gone)
            placed.removeFirst(gone.count)
        }
    }

    private func savePlaced() {
        defaults.set(placed, forKey: Self.placedKey)
    }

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
        forwarder != nil && macForwardsLocalhost(macID)
    }

    /// Whether `url` (a Mac `localhost:<port>` page) may load in the tab `key`.
    private func loopbackPolicy(_ url: URL, key: String) -> BrowserTabModel.LoopbackForward {
        let macID = Self.macID(ofKey: key)
        guard let target = PhoneReach.forwardingTarget(url), let forwarder else { return .macOnly(detail: nil) }
        let allowed = PhoneReach(url) == .macLoopback ? macForwardsLocalhost(macID) : macForwardsPrivateHost(macID)
        guard allowed else {
            return .macOnly(detail: String(localized: "Update cmux on the Mac to open its localhost pages on this iPhone. The mirrored page can show it now."))
        }
        // A Cloud machine's `localhost` page goes through a Mac that names the machine;
        // an older Mac would serve its own port instead, so the tab mirrors.
        let machine = target.host == nil ? machineOfTab(key) : nil
        if machine != nil, !macForwardsMachines(macID) {
            return .macOnly(detail: String(localized: "Update cmux on the Mac to open its Cloud machines' localhost pages on this iPhone. The mirrored page can show it now."))
        }
        // One port, one Mac (or Cloud machine): the port forwards elsewhere and a tab
        // there on this iPhone still shows it (a tab that was refused the port never holds it).
        let owner = forwarder.forwardsElsewhere(host: target.host, port: target.port, than: macID, machine: machine)
        let shownThere = nativeKeys.contains { other in
            other != key && (Self.macID(ofKey: other) != macID || (target.host == nil && machineOfTab(other) != machine))
                && models[other]?.problem == nil
                && entries[other]?.url.flatMap(URL.init(string:)).flatMap(PhoneReach.forwardingTarget) == target
        }
        if owner && shownThere {
            return .macOnly(detail: String(localized: "Another Mac's tab on this iPhone shows \(target.host ?? "localhost"):\(target.port). Mirror this one, or close that tab first."))
        }
        return .forwarded
    }

    /// Readies `url`'s port on this iPhone, forwarded to the Mac of the tab `key`.
    private func forward(_ url: URL, key: String) async -> BrowserTabModel.LoopbackForward {
        guard case .forwarded = loopbackPolicy(url, key: key), let forwarder,
              let target = PhoneReach.forwardingTarget(url) else {
            return loopbackPolicy(url, key: key)
        }
        guard target.host == nil else { return .macOnly(detail: nil) }
        do throws(LocalhostForwarder.Failure) {
            try await forwarder.forward(port: target.port, host: target.host, macID: Self.macID(ofKey: key), machine: machineOfTab(key))
            // The tab closed or mirrored while the port was starting: nothing keeps it.
            guard nativeKeys.contains(key) else {
                retainPorts()
                return .forwarded
            }
            tabTargets[key, default: []].insert(target)
            return .forwarded
        } catch .portInUse {
            return .macOnly(detail: String(localized: "Another app on this iPhone uses port \(target.port), so the mirrored page has to show it."))
        } catch .targetInUse {
            return .macOnly(detail: String(localized: "Another Mac's tab on this iPhone uses port \(target.port) for a different host, so the mirrored page has to show it."))
        } catch {
            return .macOnly(detail: nil)
        }
    }

    /// Stops forwarding ports no tab on this iPhone shows any more.
    private func retainPorts() {
        guard let forwarder else { return }
        tabTargets = tabTargets.filter { nativeKeys.contains($0.key) }
        let shown = nativeKeys.compactMap { entries[$0]?.url.flatMap(URL.init(string:)).flatMap(PhoneReach.forwardingTarget) }
            .filter { $0.host == nil }
        forwarder.retain(ports: Set(shown.map(\.port)).union(tabTargets.values.joined().filter { $0.host == nil }.map(\.port)))
        let proxyTargets = tabTargets.compactMap { key, targets -> [LocalhostForwarder.ProxyTarget]? in
            guard nativeKeys.contains(key) else { return nil }
            return targets.filter { $0.host != nil }.map { .init(target: $0, macID: Self.macID(ofKey: key)) }
        }.flatMap { $0 }
        forwarder.retain(proxies: Set(proxyTargets))
    }

    public func isNative(tab: String, macID: String?) -> Bool {
        nativeKeys.contains(Self.key(tab: tab, macID: macID))
    }

    /// An already-instantiated phone page for this tab without creating a new `WKWebView`.
    public func existingModel(tab: String, macID: String?) -> BrowserTabModel? {
        let key = Self.key(tab: tab, macID: macID)
        guard nativeKeys.contains(key) else { return nil }
        return models[key]
    }

    /// The remembered URL of a native tab, without instantiating its `WKWebView`.
    public func savedURL(tab: String, macID: String?) -> URL? {
        let key = Self.key(tab: tab, macID: macID)
        guard nativeKeys.contains(key) else { return nil }
        return entries[key]?.url.flatMap(URL.init(string:))
    }

    /// The phone's page of a tab shown on this iPhone (nil: the tab is mirrored).
    public func model(tab: String, macID: String?) -> BrowserTabModel? {
        let key = Self.key(tab: tab, macID: macID)
        guard nativeKeys.contains(key) else { return nil }
        if let model = models[key] {
            touch(key)
            return model
        }
        // Shown on the phone before this launch: the page opens where it was.
        return makeModel(key: key, url: entries[key]?.url.flatMap(URL.init(string:)))
    }

    /// Shows the tab on this iPhone at the Mac's current address. When the Mac hands
    /// over sign-ins, the tab's site data goes into the phone's store first, then the
    /// page loads (`onHandOff` says whether any came).
    @discardableResult
    func open(tab: String, macID: String?, at url: URL?,
              onHandOff: (@MainActor (Bool) -> Void)? = nil) -> BrowserTabModel {
        let key = Self.key(tab: tab, macID: macID)
        let start = url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
        entries[key] = Entry(url: start?.absoluteString)
        nativeKeys.insert(key)
        save()
        let model: BrowserTabModel
        if let existing = models[key] {
            // Back on the phone after mirroring: the page follows the Mac, keeping
            // the phone's own history behind it.
            existing.clearProblem()
            touch(key)
            model = existing
        } else {
            model = makeModel(key: key, url: nil)
        }
        guard let start, let siteData, macHandsSiteData(macID), ["http", "https"].contains(start.scheme?.lowercased()) else {
            if let start, model.url != start || PhoneReach(start) == .privateNetwork { model.load(start) }
            return model
        }
        // Reload even when already there: the page now has the Mac's sign-in.
        model.load(start, handOff: {
            await siteData(macID, tab, start.absoluteString).flatMap(SiteDataHandOff.decode)
        }, onHandOff: onHandOff)
        return model
    }

    /// Back to the mirror. Returns the address the Mac should go to: the phone's
    /// page (or the address the phone could not show) when the person browsed,
    /// else nil (the Mac's page stays as it is).
    func close(tab: String, macID: String?) -> URL? {
        let key = Self.key(tab: tab, macID: macID)
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        nativeKeys.remove(key)
        save()
        let model = models[key]
        // Read before pausing: stopping a load puts the web view back on the last page.
        let now = model?.problem?.url ?? model?.url ?? entry.url.flatMap(URL.init(string:))
        // A bounded number of paused web views stay for the next "Open on iPhone"
        // (history and scroll), but stop playing or loading behind the mirror.
        model?.pause()
        if model != nil { touch(key) }
        enforceCap(sparing: nil)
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
        for key in Set(nativeKeys).union(models.keys) where !tabs.contains(Self.tab(ofKey: key)) { forget(key) }
    }

    /// A new workspace's placeholder tab became the Mac's real tab.
    public func rename(tab old: String, to new: String) {
        guard old != new else { return }
        for key in Set(nativeKeys).union(models.keys) where Self.tab(ofKey: key) == old {
            let next = key.replacingOccurrences(of: old, with: new, options: [.anchored, .backwards])
            if let entry = entries.removeValue(forKey: key) { entries[next] = entry }
            if let model = models.removeValue(forKey: key) {
                models[next] = model
                observe(model, key: next)
            }
            if let stamp = lastUsed.removeValue(forKey: key) { lastUsed[next] = stamp }
            if let targets = tabTargets.removeValue(forKey: key) { tabTargets[next] = targets }
            if nativeKeys.remove(key) != nil { nativeKeys.insert(next) }
        }
        for (index, key) in placed.enumerated() where Self.tab(ofKey: key) == old {
            let next = key.replacingOccurrences(of: old, with: new, options: [.anchored, .backwards])
            placed[index] = next
            placedSet.remove(key)
            placedSet.insert(next)
        }
        savePlaced()
        save()
    }

    private func forget(_ key: String) {
        evictModel(for: key)
        nativeKeys.remove(key)
        if entries.removeValue(forKey: key) != nil { save() }
        retainPorts()
    }

    private func makeModel(key: String, url: URL?) -> BrowserTabModel {
        let model = BrowserTabModel(url: nil, guardsMacAddresses: true, storeIdentifier: storeIdentifier(for: key))
        observe(model, key: key)
        models[key] = model
        touch(key)
        enforceCap(sparing: key)
        if let url { model.load(url) }
        return model
    }

    private func touch(_ key: String) {
        useClock &+= 1
        lastUsed[key] = useClock
    }

    private func evictModel(for key: String) {
        models.removeValue(forKey: key)?.tearDown()
        lastUsed.removeValue(forKey: key)
    }

    private func enforceCap(sparing protectedKey: String?) {
        let pausedKeys = models.keys.filter { !nativeKeys.contains($0) && $0 != protectedKey }
        if pausedKeys.count > Self.pausedModelCap {
            let excess = pausedKeys.sorted { (lastUsed[$0] ?? 0) < (lastUsed[$1] ?? 0) }
                .prefix(pausedKeys.count - Self.pausedModelCap)
            for key in excess { evictModel(for: key) }
        }
        while models.count > Self.modelCap {
            let candidates = models.keys.filter { $0 != protectedKey }
            guard let victim = candidates.min(by: { lhs, rhs in
                let lhsPaused = !nativeKeys.contains(lhs)
                let rhsPaused = !nativeKeys.contains(rhs)
                if lhsPaused != rhsPaused { return lhsPaused }
                let lhsOffscreen = models[lhs]?.webView.window == nil
                let rhsOffscreen = models[rhs]?.webView.window == nil
                if lhsOffscreen != rhsOffscreen { return lhsOffscreen }
                return (lastUsed[lhs] ?? 0) < (lastUsed[rhs] ?? 0)
            }) else { break }
            evictModel(for: victim)
        }
    }

    /// Drops paused and off-screen browser web views on memory pressure; native tabs keep their saved URLs.
    func trimInactive() {
        for (key, model) in Array(models) {
            if !nativeKeys.contains(key) || model.webView.window == nil {
                evictModel(for: key)
            }
        }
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
        model.preparePrivateHost = { [weak self] url in
            await self?.preparePrivateHost(url, key: key)
        }
        model.loopbackIsOpen = { [weak self] url in
            guard let self, let port = PhoneReach.port(url) else { return false }
            return self.forwarder?.ports.contains(port) == true
        }
        model.loopbackRefusal = { [weak self] url in
            guard let target = PhoneReach.forwardingTarget(url) else { return nil }
            return self?.forwarder?.refusal(host: target.host, port: target.port)
        }
        if readMacHTML != nil {
            let macID = Self.macID(ofKey: key)
            model.readMacHTML = { [weak self] url in
                guard let read = self?.readMacHTML else { throw MacHTMLUnavailable() }
                return try await read(url, macID)
            }
        }
    }

    private func preparePrivateHost(_ url: URL, key: String) async -> LocalhostForwarder.ProxyRoute? {
        guard PhoneReach(url) == .privateNetwork,
              macForwardsPrivateHost(Self.macID(ofKey: key)),
              let target = PhoneReach.forwardingTarget(url), let host = target.host, let forwarder else { return nil }
        do {
            let route = try await forwarder.proxy(host: host, port: target.port, macID: Self.macID(ofKey: key))
            guard nativeKeys.contains(key) else {
                retainPorts()
                return nil
            }
            tabTargets[key, default: []].insert(target)
            return route
        } catch {
            return nil
        }
    }

    private func storeIdentifier(for key: String) -> UUID {
        let defaultsKey = Self.storeIDPrefix + key
        if let raw = defaults.string(forKey: defaultsKey), let id = UUID(uuidString: raw) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: defaultsKey)
        return id
    }

    private func remember(_ url: URL, for key: String) {
        guard var entry = entries[key], entry.url != url.absoluteString else { return }
        entry.url = url.absoluteString
        entries[key] = entry
        save()
        retainPorts()
    }

    private func noteBrowsed(_ key: String) {
        guard var entry = entries[key], !entry.browsed else { return }
        entry.browsed = true
        entries[key] = entry
        save()
    }

    private func save() {
        if entries.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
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
        return portForAddress(url)
    }

    /// The channel target for a loopback or named private host.
    static func forwardingTarget(_ url: URL) -> LocalhostForwarder.Target? {
        let reach = PhoneReach(url)
        guard reach == .macLoopback || reach == .privateNetwork, let port = portForAddress(url) else { return nil }
        let host = reach == .macLoopback ? nil : url.host(percentEncoded: false)
        return LocalhostForwarder.Target(host: host, port: port)
    }

    static func portForAddress(_ url: URL) -> UInt16? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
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
