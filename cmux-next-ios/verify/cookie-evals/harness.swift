// The phone's half of a sign-in hand-off, run on a Mac: `SiteDataHandOff.swift` as the app ships it, a private
// (never saved) data store, and a web view that names itself an iPhone. Compiled by run.py with that one file.
//
// stdin: one JSON job per line {id, url, frame, probe, preload, settle}. stdout: one JSON result per line.
// `frame` holds a person's real cookies: it lives in this process's memory only and no result repeats any of it.
// Offscreen, accessory process: it never becomes active or shows a window.
import AppKit
import WebKit

struct Job: Decodable {
    var id: String
    var url: String
    /// hostd's site-data frame, base64; nil: the page loads with nothing (the signed-out control).
    var frame: String?
    /// A JavaScript function body (async) returning a JSON object of booleans, counts and page paths.
    var probe: String
    /// The phone opened the page signed out before the hand-off (its store holds the site's own cookies).
    var preload: Bool?
    /// Names itself desktop Safari (a site that refuses phones: is the session there?).
    var desktop: Bool?
    var settle: Double?
}

@MainActor final class Page: NSObject, WKNavigationDelegate {
    let web: WKWebView
    private(set) var loadError: String?
    private var done: CheckedContinuation<Void, Never>?
    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: configuration)
        web.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
        super.init()
        web.navigationDelegate = self
    }
    /// A navigation the page replaced with another is not a failure.
    private func failed(_ error: any Error) {
        let error = error as NSError
        guard error.code != NSURLErrorCancelled, error.code != 102 else { return }
        loadError = "\(error.domain) \(error.code)"
        finish()
    }
    private func finish() { done?.resume(); done = nil }
    /// The fixture server's own certificate, on this Mac's loopback only.
    func webView(_: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.host.hasSuffix(".localhost"), let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
    func webView(_: WKWebView, didFinish _: WKNavigation!) { finish() }
    func webView(_: WKWebView, didFail _: WKNavigation!, withError error: any Error) { failed(error) }
    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: any Error) { failed(error) }
    func load(_ url: URL, settle: Double) async {
        let deadline = Task { @MainActor in try? await Task.sleep(for: .seconds(12)); if !Task.isCancelled { self.finish() } }
        loadError = nil
        await withCheckedContinuation { done = $0; web.load(URLRequest(url: url)) }
        deadline.cancel()
        // Pages that sign in from storage or refresh a token do it after `load`.
        try? await Task.sleep(for: .seconds(settle))
    }
}

@MainActor func run(_ job: Job) async -> [String: Any] {
    guard let url = URL(string: job.url) else { return ["id": job.id, "error": "url"] }
    let page = Page()
    if job.desktop == true { page.web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15" }
    let settle = job.settle ?? 5
    var out: [String: Any] = ["id": job.id]
    if job.preload == true { await page.load(url, settle: min(settle, 3)) }
    if let text = job.frame {
        guard let data = Data(base64Encoded: text), let handOff = SiteDataHandOff.decode(data)?.bounded(pageURL: url) else {
            return out.merging(["error": "nothing usable came"]) { $1 }
        }
        let started = ContinuousClock.now
        await handOff.apply(to: page.web)
        let took = started.duration(to: .now)
        out["applyMs"] = Int(took.components.seconds * 1000) + Int(took.components.attoseconds / 1_000_000_000_000_000)
        out["sent"] = handOff.cookies.count
        let store = page.web.configuration.websiteDataStore.httpCookieStore
        let kept = Set(await store.allCookies().map { "\($0.name)\u{0}\($0.domain)\u{0}\($0.path)" })
        // Names only: which cookies WebKit would not keep.
        out["refused"] = handOff.cookies.filter { !kept.contains("\($0.name)\u{0}\($0.domain)\u{0}\($0.path)") }.map(\.name).sorted()
    }
    await page.load(url, settle: settle)
    if let error = page.loadError { out["loadError"] = error }
    do {
        out["probe"] = try await page.web.callAsyncJavaScript(job.probe, arguments: [:], contentWorld: .page) ?? NSNull()
    } catch {
        out["probeError"] = "\((error as NSError).domain) \((error as NSError).code)"
    }
    return out
}

@main struct Harness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var jobs: [Job] = []
            while let line = readLine() { if let job = try? JSONDecoder().decode(Job.self, from: Data(line.utf8)) { jobs.append(job) } }
            let running = jobs.map { job in
                Task { @MainActor in
                    let result = await run(job)
                    if let data = try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys) {
                        FileHandle.standardOutput.write(data + Data("\n".utf8))
                    }
                }
            }
            for task in running { await task.value }
            exit(0)
        }
        app.run()
    }
}
