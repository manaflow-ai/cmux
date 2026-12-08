import Foundation
import os

/// A shim download event (DOWNLOAD_STARTED / _PROGRESS / _DONE in
/// cmux_cef_shim.h), decoded. `id` is the shim's download token.
nonisolated enum CEFDownloadEvent: Equatable, Sendable {
    enum End: Int64, Equatable, Sendable {
        case complete = 1
        case cancelled = 2
        case interrupted = 3
    }

    /// Chromium waits for the path (`cmux_shim_download_continue`).
    /// `browser` is the tab, or 0.
    case started(id: Int32, browser: Int32, url: String, suggestedName: String, totalBytes: Int64?)
    case progress(id: Int32, receivedBytes: Int64, totalBytes: Int64?, bytesPerSecond: Int64?, paused: Bool)
    /// `reason` is Chromium's interrupt reason (0 when none).
    case done(id: Int32, end: End, reason: Int64, path: String)
    /// Chromium API 44 download danger type / insecure download status change (CMUX-2530).
    case security(id: Int32, dangerType: Int32, insecureStatus: Int32, path: String, url: String)

    init?(kind: Int32, browser: Int32, id: Int32, a: Int64, b: Int64, s1: String, s2: String) {
        switch kind {
        case 34: self = .started(id: id, browser: browser, url: s1, suggestedName: s2, totalBytes: a > 0 ? a : nil)
        case 35:
            self = .progress(id: id, receivedBytes: max(a, 0), totalBytes: b > 0 ? b : nil,
                             bytesPerSecond: Int64(s1), paused: s2 == "paused")
        case 36:
            guard let end = End(rawValue: a) else { return nil }
            self = .done(id: id, end: end, reason: b, path: s1)
        case 56:
            self = .security(id: id, dangerType: Int32(truncatingIfNeeded: a),
                             insecureStatus: Int32(truncatingIfNeeded: b), path: s1, url: s2)
        default: return nil
        }
    }
}

/// What `CEFDownloads` needs from the shim (`cmux_shim_download_*`); tests
/// pass a fake.
struct CEFDownloadShim {
    /// Starts a download of a URL with a tab's request context.
    var start: (_ browser: Int32, _ url: String) -> Bool
    /// Answers DOWNLOAD_STARTED (by token) with a path; "" cancels.
    var answer: (_ id: Int32, _ path: String) -> Void
    /// 0 cancel, 1 pause, 2 resume (a cancel before the first update is
    /// held by the shim and applied then).
    var control: (_ id: Int32, _ command: Int32) -> Void
    /// Fork API 44: approves a dangerous download (`cmux_shim_download_validate_dangerous`).
    var validateDangerous: (_ id: Int32) -> Bool = { _ in false }
    /// Fork API 44: approves an insecure HTTP download (`cmux_shim_download_validate_insecure`).
    var validateInsecure: (_ id: Int32) -> Bool = { _ in false }
}

/// Chromium downloads as engine-neutral `BrowserDownload`s. Every download
/// Chromium starts (a page's, Option-click, Save Link As, a click mapped to
/// a download) asks here for its path; the answer follows
/// `BrowserDownloadPolicy.place` (a temporary sibling of the Downloads file
/// or of the file the person chose, moved into place when it completes).
/// The tab that started it sends `.download` to the App, which keeps one
/// downloads list for both engines. Ids are the shim's download tokens,
/// unique across profiles (Chromium's own ids are per profile).
final class CEFDownloads {
    private let shim: () -> CEFDownloadShim?
    /// Where downloads go without a chosen file.
    var directory: () -> URL = { DownloadDestination.defaultDirectory }
    /// Names running downloads hold (shared with WebKit's downloads).
    var reservations: BrowserDownloadReservations = .shared
    /// Whether a download page `browser` started may go ahead (the tab's
    /// `AutomaticDownloadGate`); calls `decide` once. Downloads cmux starts
    /// itself (`download`, `save`) never ask.
    var admit: (_ browser: Int32, _ decide: @escaping (AutomaticDownloadGate.Outcome, _ site: String?) -> Void) -> Void = { _, decide in decide(.allowed, nil) }
    /// Whether tab `browser` is on a restored page's own first load, which starts no download
    /// (`CEFTab.refusesDownloadsUntilGesture`): a restored tab whose address is a file downloaded it again at every
    /// relaunch. Downloads cmux starts itself never ask.
    var refusesWithoutGesture: (_ browser: Int32) -> Bool = { _ in false }
    /// Hands a started download to the App through tab `browser`.
    var deliver: (_ browser: Int32, _ download: BrowserDownload) -> Void = { _, _ in }
    /// Safe Browsing URL checker for download sources (CMUX-2524/2530).
    var safeBrowsing: () -> SafeBrowsingService? = { nil }
    /// Current HTTPS-First mode for insecure HTTP / mixed-content download warnings (CMUX-2530).
    var httpsFirstMode: () -> BrowserHTTPSFirstMode = { .balanced }
    /// Current committed URL of tab `browser`, to detect mixed-content HTTP downloads from HTTPS pages.
    var pageURL: (_ browser: Int32) -> URL? = { _ in nil }
    let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.downloads")

    private var items: [Int32: BrowserDownload] = [:]
    /// Files the person chose (Save Link As…), waiting for their download.
    private var chosen: [(browser: Int32, url: String, destination: URL)] = []
    /// Links cmux itself downloads (`download`), waiting for their download.
    private var started: [(browser: Int32, url: String)] = []
    /// Page downloads waiting for `admit`'s answer, by token.
    private var admitting: Set<Int32> = []
    /// Downloads whose file name is being looked up (`start`), by token.
    private var placing: Set<Int32> = []
    /// Downloads flagged by Chromium API 44 danger/insecure events, tracking which
    /// validations (`dangerous`, `insecure`) must be called on Keep Anyway.
    private var chromiumWarned: [Int32: (dangerous: Bool, insecure: Bool)] = [:]
    /// Downloads flagged by cmux's Swift Safe Browsing / HTTPS-First checks, by token.
    private var swiftWarned: [Int32: (dangerous: Bool, insecure: Bool)] = [:]
    /// Originating browser IDs by download token (used for mixed-content checks on redirects).
    private var downloadBrowsers: [Int32: Int32] = [:]
    /// Redirected URLs already checked via Safe Browsing / HTTPS-First per download token.
    private var checkedRedirectURLs: [Int32: Set<String>] = [:]

    init(shim: @escaping () -> CEFDownloadShim?) {
        self.shim = shim
    }

    /// The schemes a download may start from: http, https, data, blob;
    /// never file: (the shim refuses the others too).
    static let downloadableSchemes: Set<String> = ["http", "https", "data", "blob"]

    static func isDownloadable(_ url: String) -> Bool {
        guard let colon = url.firstIndex(of: ":") else { return false }
        return downloadableSchemes.contains(url[..<colon].lowercased())
    }

    /// Downloads `url` with tab `browser`'s session into the Downloads folder.
    func download(_ url: String, browser: Int32) -> Bool {
        guard Self.isDownloadable(url) else {
            logger.error("download refused: not a web URL")
            return false
        }
        guard let shim = shim() else { return false }
        started.append((browser, url))
        if started.count > 16 { started.removeFirst(started.count - 16) }
        guard shim.start(browser, url) else {
            if let index = started.lastIndex(where: { $0.browser == browser && $0.url == url }) { started.remove(at: index) }
            return false
        }
        return true
    }

    /// Downloads `url` with tab `browser`'s session into `destination`, a
    /// file the person chose.
    func save(_ url: URL, to destination: URL, browser: Int32) -> Bool {
        let address = url.absoluteString
        guard Self.isDownloadable(address), let shim = shim() else { return false }
        chosen.append((browser, address, destination))
        if chosen.count > 16 { chosen.removeFirst(chosen.count - 16) }
        guard shim.start(browser, address) else {
            chosen.removeAll { $0.browser == browser && $0.url == address && $0.destination == destination }
            return false
        }
        return true
    }

    func handle(_ event: CEFDownloadEvent) {
        switch event {
        case let .started(id, browser, url, suggestedName, total):
            admitThenStart(id: id, browser: browser, url: url, suggestedName: suggestedName, total: total)
        case let .progress(id, received, total, speed, paused):
            items[id]?.update(received: received, total: total, bytesPerSecond: speed, paused: paused)
        case let .security(id, dangerType, insecureStatus, _, url):
            applySecurity(id: id, dangerType: dangerType, insecureStatus: insecureStatus, url: url)
        case let .done(id, end, reason, path):
            chromiumWarned.removeValue(forKey: id)
            swiftWarned.removeValue(forKey: id)
            downloadBrowsers.removeValue(forKey: id)
            checkedRedirectURLs.removeValue(forKey: id)
            // Chromium ended it while the question was open: nothing started.
            if admitting.remove(id) != nil || placing.remove(id) != nil { return }
            guard let item = items.removeValue(forKey: id) else { return }
            if end == .complete, let written = item.placement?.temporaryURL, !path.isEmpty,
               URL(filePath: path).standardizedFileURL != written.standardizedFileURL {
                logger.error("download \(id) ended at another path than cmux chose")
            }
            switch end {
            case .complete: item.complete(.finished)
            case .cancelled: item.complete(.cancelled)
            case .interrupted: item.complete(.failed("interrupted (\(reason))"))
            }
            logger.notice("download \(id) ended: \(String(describing: end), privacy: .public)")
        }
    }

    /// A download cmux started (Save Link As, Download Linked File) goes
    /// ahead; a page's own asks the tab's gate first. A refused one is
    /// cancelled silently: no file, nothing in the downloads list.
    private func admitThenStart(id: Int32, browser: Int32, url: String, suggestedName: String, total: Int64?) {
        // Chromium resuming a download it interrupted asks again under the
        // same token: it goes on into its file, in its row, without asking.
        if let item = items[id], let file = item.placement?.temporaryURL {
            shim()?.answer(id, file.path(percentEncoded: false))
            logger.notice("download \(id) resumes by Chromium")
            return
        }
        let pick = chosen.firstIndex { $0.browser == browser && $0.url == url }.map { chosen.remove(at: $0).destination }
        if pick != nil || takeStarted(browser: browser, url: url) {
            return start(id: id, browser: browser, url: url, suggestedName: suggestedName, total: total, pick: pick)
        }
        if refusesWithoutGesture(browser) {
            shim()?.answer(id, "")
            logger.notice("download \(id) not started for tab \(browser): a restored page's own load, no gesture")
            return
        }
        admitting.insert(id)
        admit(browser) { [weak self] outcome, site in
            guard let self, admitting.remove(id) != nil else { return }
            guard outcome == .allowed else {
                shim()?.answer(id, "")
                logger.notice("download \(id) refused for tab \(browser): automatic downloads")
                // Listed blocked, with the reason and the site whose
                // setting blocked it: no refusal is silent.
                if let reason = AutomaticDownloadGate.blockedReason(outcome) {
                    deliver(browser, .blocked(sourceURL: URL(string: url), suggestedName: suggestedName, site: site, reason: reason))
                }
                return
            }
            start(id: id, browser: browser, url: url, suggestedName: suggestedName, total: total, pick: nil)
        }
    }

    private func takeStarted(browser: Int32, url: String) -> Bool {
        guard let index = started.firstIndex(where: { $0.browser == browser && $0.url == url }) else { return false }
        started.remove(at: index)
        return true
    }

    private func start(id: Int32, browser: Int32, url: String, suggestedName: String, total: Int64?, pick: URL?) {
        guard let shim = shim() else { return }
        let directory = directory()
        // The name is looked up off the main thread (a protected folder's
        // first look waits for the access prompt); Chromium waits for the answer.
        placing.insert(id)
        let reservations = reservations
        let service = safeBrowsing()
        let source = URL(string: url)
        Task { [weak self] in
            let placed = await BrowserDownloadPolicy.place(chosen: pick, suggestedFilename: suggestedName,
                                                           directory: directory, reservations: reservations)
            var safeBrowsingDanger: BrowserDownloadDanger?
            if case .success = placed, let source, let service, service.covers(source),
               case .unsafe(let threat) = await service.verdict(source, isMainFrame: false) {
                safeBrowsingDanger = .fromSafeBrowsing(threat)
            }
            // Chromium ended it (or the runtime went) while placement or Safe Browsing ran.
            guard let self, placing.remove(id) != nil else {
                if case .success(let placement) = placed { placement.discard() }
                return
            }
            switch placed {
            case .success(let placement):
                start(id: id, browser: browser, url: url, suggestedName: suggestedName, total: total, pick: pick,
                      shim: shim, placement: placement, safeBrowsingDanger: safeBrowsingDanger)
            case .failure(let failure):
                shim.answer(id, "")
                let item = BrowserDownload(sourceURL: source, filename: DownloadDestination.sanitizedFilename(suggestedName))
                logger.error("download \(id) refused: \(failure.reason, privacy: .public)")
                deliver(browser, item)
                item.complete(.failed(failure.reason))
            }
        }
    }

    private func start(id: Int32, browser: Int32, url: String, suggestedName: String, total: Int64?, pick: URL?,
                       shim: CEFDownloadShim, placement: BrowserDownloadPlacement,
                       safeBrowsingDanger: BrowserDownloadDanger?) {
        // The chosen file stays until the download completes (a failed one
        // keeps it); the download writes a temporary sibling.
        let item = BrowserDownload(sourceURL: URL(string: url), filename: placement.finalURL.lastPathComponent,
                                   suggestedFilename: DownloadDestination.sanitizedFilename(suggestedName))
        item.destination = placement.finalURL
        item.placement = placement
        item.update(received: 0, total: total)
        item.cancelHandler = { shim.control(id, 0) }
        item.pauseHandler = { paused in shim.control(id, paused ? 1 : 2) }
        item.discardWarningHandler = { shim.control(id, 0) }
        downloadBrowsers[id] = browser
        let extensionDanger = BrowserDownloadDanger.dangerousExtensionDanger(for: suggestedName)
        let insecureDanger = URL(string: url).flatMap { httpsFirstMode().insecureDownloadDanger(for: $0, fromPage: pageURL(browser)) }
        if let danger = safeBrowsingDanger ?? extensionDanger ?? insecureDanger {
            let isDangerous = (safeBrowsingDanger?.isDangerous ?? false) || extensionDanger != nil
            swiftWarned[id] = (dangerous: isDangerous, insecure: insecureDanger != nil)
            item.flagSecurityWarning(danger)
            installKeepHandler(for: id, item: item)
        }
        if let source = URL(string: url), ["http", "https"].contains(source.scheme?.lowercased()) {
            // Retry starts it again from its tab, to the file the person chose if they chose one.
            item.retryHandler = { [weak self] in
                guard let self else { return false }
                return pick.map { save(source, to: $0, browser: browser) } ?? download(url, browser: browser)
            }
        }
        items[id] = item
        shim.answer(id, placement.temporaryURL.path(percentEncoded: false))
        logger.notice("download \(id) started for tab \(browser), chosen=\(pick != nil)")
        deliver(browser, item)
    }

    private func installKeepHandler(for id: Int32, item: BrowserDownload) {
        item.keepWarningHandler = { [weak self] in
            guard let self else { return false }
            let cr = self.chromiumWarned[id]
            let sw = self.swiftWarned[id]
            let needsDangerous = (cr?.dangerous ?? false) || (sw?.dangerous ?? false)
            let needsInsecure = (cr?.insecure ?? false) || (sw?.insecure ?? false)
            if cr != nil, let shim = self.shim() {
                if cr?.dangerous == true, !shim.validateDangerous(id) { return false }
                if cr?.insecure == true, !shim.validateInsecure(id) { return false }
            } else if let shim = self.shim() {
                if needsDangerous { _ = shim.validateDangerous(id) }
                if needsInsecure { _ = shim.validateInsecure(id) }
            }
            self.swiftWarned.removeValue(forKey: id)
            self.chromiumWarned.removeValue(forKey: id)
            return true
        }
    }

    private func applySecurity(id: Int32, dangerType: Int32, insecureStatus: Int32, url: String) {
        guard let item = items[id] else { return }
        if !url.isEmpty, url != item.sourceURL?.absoluteString,
           checkedRedirectURLs[id, default: []].insert(url).inserted,
           let redirected = URL(string: url) {
            let browser = downloadBrowsers[id] ?? 0
            if let insecureDanger = httpsFirstMode().insecureDownloadDanger(for: redirected, fromPage: pageURL(browser)) {
                let prev = swiftWarned[id] ?? (false, false)
                swiftWarned[id] = (prev.dangerous, true)
                if item.securityWarning?.isDangerous != true {
                    item.flagSecurityWarning(insecureDanger)
                }
                installKeepHandler(for: id, item: item)
            }
            if let service = safeBrowsing(), service.covers(redirected) {
                Task { [weak self, weak item] in
                    guard case .unsafe(let threat) = await service.verdict(redirected, isMainFrame: false),
                          let self, let item, self.items[id] === item else { return }
                    let prev = self.swiftWarned[id] ?? (false, false)
                    self.swiftWarned[id] = (true, prev.insecure)
                    item.flagSecurityWarning(.fromSafeBrowsing(threat))
                    self.installKeepHandler(for: id, item: item)
                }
            }
        }
        guard let danger = BrowserDownloadDanger.fromChromium(dangerType: dangerType, insecureStatus: insecureStatus) else {
            if chromiumWarned.removeValue(forKey: id) != nil, swiftWarned[id] == nil {
                item.clearSecurityWarning()
            }
            return
        }
        let prev = chromiumWarned[id] ?? (false, false)
        chromiumWarned[id] = (dangerous: prev.dangerous || danger.isDangerous, insecure: prev.insecure || insecureStatus >= 3)
        if item.securityWarning?.isDangerous != true || danger.isDangerous {
            item.flagSecurityWarning(danger)
        }
        installKeepHandler(for: id, item: item)
        logger.notice("download \(id) flagged security warning: \(danger.rawValue, privacy: .public) danger=\(dangerType) insecure=\(insecureStatus)")
    }
}

extension CEFRuntime {
    /// Downloads: every one asks for its path here (`BrowserDownloadPolicy`).
    /// The runtime is process-wide, and so are its downloads.
    var downloads: CEFDownloads { CEFDownloads.shared }
}

extension CEFDownloads {
    // lint:allow singleton - CefInitialize runs once per process, so CEFRuntime.shared is process-wide and so are its downloads
    static let shared = forRuntime(.shared)

    /// The runtime's downloads: the loaded shim, delivered through the tab.
    static func forRuntime(_ runtime: CEFRuntime) -> CEFDownloads {
        let downloads = CEFDownloads { [weak runtime] () -> CEFDownloadShim? in
            guard let shim = runtime?.shim else { return nil }
            return CEFDownloadShim(
                start: { browser, url in url.withCString { shim.downloadURL(browser, $0) } == 1 },
                answer: { id, path in _ = path.withCString { shim.downloadContinue(id, $0) } },
                control: { id, command in _ = shim.downloadControl(id, command) },
                validateDangerous: { id in shim.downloadSecurity.validateDangerous?(id) == 1 },
                validateInsecure: { id in shim.downloadSecurity.validateInsecure?(id) == 1 }
            )
        }
        downloads.safeBrowsing = { [weak runtime] in runtime?.security.safeBrowsingGate?.service }
        downloads.httpsFirstMode = { [weak runtime] in runtime?.security.httpsFirstMode ?? .balanced }
        downloads.pageURL = { [weak runtime] browser in runtime?.tabsByBrowser[browser]?.committedURL }
        let logger = downloads.logger
        // A page's download asks its tab (`AutomaticDownloadGate`); one
        // without a cmux tab is not in the downloads list and goes ahead.
        downloads.admit = { [weak runtime] (browser: Int32, decide: @escaping (AutomaticDownloadGate.Outcome, String?) -> Void) in
            guard let tab = runtime?.tabsByBrowser[browser] else { return decide(.allowed, nil) }
            let site = tab.committedURL.flatMap(PageInfoSite.origin(of:))
            tab.automaticDownloads.request(site: site) { decide($0, site) }
        }
        downloads.refusesWithoutGesture = { [weak runtime] browser in runtime?.tabsByBrowser[browser]?.refusesDownloadsUntilGesture == true }
        downloads.deliver = { [weak runtime] (browser: Int32, item: BrowserDownload) in
            guard let tab = runtime?.tabsByBrowser[browser] else {
                logger.error("download for tab \(browser) without a cmux tab: not in the downloads list")
                return
            }
            tab.emit(.download(item))
        }
        return downloads
    }
}
