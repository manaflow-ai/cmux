import Foundation
import WebKit

/// Downloads of one WebKit tab: WebKit hands a `WKDownload` here, which
/// mirrors it into a `BrowserDownload` for the host (the tab's `.download`
/// intent) and writes it where `BrowserDownloadPolicy` places it (a temporary
/// sibling of the engine-folder file or of the file the person chose, moved
/// into place when it completes). The tab owns this (`WebKitTab.downloads`).
@MainActor
final class WebKitDownloads: NSObject, WKDownloadDelegate {
    private weak var tab: WebKitTab?
    private var items: [ObjectIdentifier: BrowserDownload] = [:]
    /// Files the person chose for a download (Save Link As…), by download.
    private var chosenDestinations: [ObjectIdentifier: URL] = [:]
    /// Paused downloads' resume data, by `BrowserDownload.id`.
    private var paused: [UUID: Data] = [:]
    /// Downloads Pause cancelled whose resume data has not come back yet.
    private var pausing: Set<ObjectIdentifier> = []
    /// Each running download's progress, mirrored into its item.
    private var progressObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]

    /// Downloads for which the person already approved an earlier insecure warning.
    private var approvedWarnings: Set<UUID> = []

    init(tab: WebKitTab) {
        self.tab = tab
    }

    /// Takes `download` over; `chosen` is the file the person picked, if any.
    func register(_ download: WKDownload, source: URL?, chosen: URL? = nil) {
        guard let tab else { return download.cancel(nil) }
        let item = BrowserDownload(sourceURL: source, filename: source?.lastPathComponent ?? "download", named: false)
        if let source, let engine = tab.engine {
            if let danger = engine.httpsFirstMode.insecureDownloadDanger(for: source, fromPage: tab.state.url) {
                item.flagSecurityWarning(danger)
                item.keepWarningHandler = { [weak self, weak item] in
                    if let item { self?.approvedWarnings.insert(item.id) }
                    return true
                }
            }
        }
        if let chosen { chosenDestinations[ObjectIdentifier(download)] = chosen }
        if let source, ["http", "https"].contains(source.scheme?.lowercased()) {
            // Retry starts it again from this tab, to the file the person chose if they chose one.
            item.retryHandler = { [weak tab] in
                // The downloads list is global: the source tab is usually hidden, and may be frozen.
                guard let tab, tab.resumeIfSuspended() else { return false }
                tab.webView.startDownload(using: URLRequest(url: source)) { [weak tab] download in
                    tab?.downloads.register(download, source: source, chosen: chosen)
                }
                return true
            }
        }
        attach(download, to: item)
        tab.emit(.download(item))
    }

    /// Mirrors `download` into `item`: a new download, or a paused one resumed.
    private func attach(_ download: WKDownload, to item: BrowserDownload) {
        items[ObjectIdentifier(download)] = item
        item.cancelHandler = { [weak self, weak download, weak item] in
            if let item { self?.paused.removeValue(forKey: item.id) }
            download?.cancel(nil)
        }
        item.pauseHandler = { [weak self, weak download, weak item] pause in
            guard let self, let item else { return }
            if pause, let download { self.pause(download, item: item) } else if !pause { self.resume(item) }
        }
        download.delegate = self
        let progress = download.progress
        let key = ObjectIdentifier(download)
        progressObservations[key] = progress.observe(\.completedUnitCount, options: [.new]) { [weak self, weak item] progress, _ in
            let received = progress.completedUnitCount, total = progress.totalUnitCount
            Task { @MainActor in
                // An update queued before Pause or the end is stale: it would clear the pause.
                guard let self, let item, self.items[key] === item, !self.pausing.contains(key) else { return }
                item.update(received: received, total: total > 0 ? total : nil)
            }
        }
    }

    /// WebKit cannot pause a download: it is cancelled with resume data
    /// (the partial file stays), and Resume starts it again from there.
    /// The download stays listed until the cancel answers: one that
    /// finishes meanwhile still lands (`finish`).
    private func pause(_ download: WKDownload, item: BrowserDownload) {
        let key = ObjectIdentifier(download)
        pausing.insert(key)
        progressObservations.removeValue(forKey: key)?.invalidate()
        item.isPaused = true
        download.cancel { [weak self, weak item] data in
            Task { @MainActor in
                guard let self else { return }
                self.pausing.remove(key)
                guard self.items.removeValue(forKey: key) != nil, let item, item.status == .inProgress else { return }
                // A server that cannot resume (no resume data) fails the download.
                guard let data else { return item.complete(.failed("cannot resume")) }
                self.paused[item.id] = data
            }
        }
    }

    private func resume(_ item: BrowserDownload) {
        guard let tab, tab.resumeIfSuspended(), let data = paused.removeValue(forKey: item.id) else { return }
        item.isPaused = false
        tab.webView.resumeDownload(fromResumeData: data) { [weak self, weak item] download in
            guard let self, let item, item.status == .inProgress else { return download.cancel(nil) }
            self.attach(download, to: item)
        }
    }

    private func finish(_ download: WKDownload, status: BrowserDownload.Status) {
        // The pause's own cancel ends no download.
        if pausing.contains(ObjectIdentifier(download)), status != .finished { return }
        // `complete` quarantines a finished file (`BrowserDownloadPolicy`).
        progressObservations.removeValue(forKey: ObjectIdentifier(download))?.invalidate()
        if let item = items.removeValue(forKey: ObjectIdentifier(download)) {
            approvedWarnings.remove(item.id)
            item.complete(status)
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        // A resumed download goes on writing its file.
        if let placed = items[ObjectIdentifier(download)]?.placement { return placed.temporaryURL }
        let chosen = chosenDestinations.removeValue(forKey: ObjectIdentifier(download))
        let directory = tab?.downloadsDirectory ?? DownloadDestination.defaultDirectory
        // The chosen file (the save panel already asked before replacing
        // it) stays until the download completes; nil cancels the download.
        // The name is looked up off the main thread (a protected folder's
        // first look waits for the access prompt).
        let placement: BrowserDownloadPlacement
        switch await BrowserDownloadPolicy.place(chosen: chosen, suggestedFilename: suggestedFilename,
                                                 directory: directory) {
        case .success(let placed): placement = placed
        case .failure(let failure):
            // No file for it: the download fails (not cancels), as in Chromium.
            finish(download, status: .failed(failure.reason))
            return nil
        }
        guard let item = items[ObjectIdentifier(download)] else {
            placement.discard()
            return nil
        }
        // Safe Browsing & insecure/mixed-content check on BOTH original and final
        // redirected URLs before landing (CMUX-2524/2530).
        let urlsToCheck = [item.sourceURL, response.url].compactMap { $0 }
        let pageURL = tab?.state.url
        let insecureDanger = urlsToCheck.compactMap { tab?.engine?.httpsFirstMode.insecureDownloadDanger(for: $0, fromPage: pageURL) }.first
        var safeBrowsingDanger: BrowserDownloadDanger?
        if let service = tab?.engine?.safeBrowsing {
            var seen = Set<String>()
            for candidate in urlsToCheck where seen.insert(candidate.absoluteString).inserted && service.covers(candidate, profile: tab?.profileID) {
                if case .unsafe(let threat) = await service.verdict(candidate, isMainFrame: false, profile: tab?.profileID) {
                    safeBrowsingDanger = .fromSafeBrowsing(threat)
                    break
                }
            }
        }
        // Re-check after awaiting Safe Browsing: the download may have been cancelled while waiting.
        guard let item = items[ObjectIdentifier(download)], item.status == .inProgress else {
            placement.discard()
            return nil
        }
        let extensionDanger = BrowserDownloadDanger.dangerousExtensionDanger(for: suggestedFilename)
        if let danger = safeBrowsingDanger ?? extensionDanger {
            item.flagSecurityWarning(danger)
            item.keepWarningHandler = { [weak self, weak item] in
                if let item { self?.approvedWarnings.insert(item.id) }
                return true
            }
        } else if let danger = insecureDanger, !approvedWarnings.contains(item.id) {
            item.flagSecurityWarning(danger)
        }
        item.suggestedFilename = DownloadDestination.sanitizedFilename(suggestedFilename)
        item.filename = placement.finalURL.lastPathComponent
        item.named()
        item.destination = placement.finalURL
        item.placement = placement
        return placement.temporaryURL
    }

    func downloadDidFinish(_ download: WKDownload) {
        finish(download, status: .finished)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let ns = error as NSError
        let cancelled = ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
        finish(download, status: cancelled ? .cancelled : .failed(ns.localizedDescription))
    }
}
