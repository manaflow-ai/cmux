#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import OSLog
import WebKit

private let log = Logger(subsystem: "dev.cmux.mobile", category: "mac-file-page")

/// Serves a tab's `cmux-mac-file:` page and everything it loads from its Mac's files, over the
/// link (`MacFileReading`, `file-preview` reads):
///
/// - Each request streams: its bytes go to the page as they come (any size; nothing is held whole).
/// - `Range` requests (a video's first bytes, a seek) get `206` from a ranged read, at most
///   ``rangeCap`` bytes each, so a player never holds a read for a whole movie.
/// - A read the link drops goes on where it stopped (the file's `modified` pins it to the same
///   file), up to ``resumeTries`` times; a link that is down is waited for (the reader's bound).
/// - At most ``readLimit`` reads at once, the page's own document never waiting behind them: a
///   report of 300 pictures fills in steadily instead of opening 300 channels at once.
/// - Markup, styles and scripts have their `file:` addresses rewritten to page addresses
///   (`MacFileAddressRewriter`), and text without a declared charset that is UTF-8 says so.
/// - A `localhost:<port>` the page names is forwarded to the Mac before the page asks for it: in
///   its markup, and in the scripts and styles it loads (a report's `app.js` calling its API). A
///   port a script makes up as it runs is not seen (the mirrored page shows it).
/// - Only a page that is itself a Mac file is served: a web page in the same tab naming a
///   `cmux-mac-file:` address gets 403 (and no CORS header lets another origin read one).
/// - The page's document failing shows the tab's card (the navigation fails with the Mac's reason);
///   anything else fails as a web server would (404, 403, 416, 504).
@MainActor
final class MacFileSchemeHandler: NSObject, WKURLSchemeHandler {
    let reader: any MacFileReading
    let macID: String?
    /// Forwards the Mac `localhost` ports a page names (nil: none are).
    var loopbackPorts: (@MainActor (Set<UInt16>) async -> Void)?

    static let readLimit = 12
    static let rangeCap: Int64 = 4 << 20
    static let resumeTries = 3
    /// How long a file's size and `modified` from a probe stand for a ranged read.
    static let factsFor: Duration = .seconds(10)

    private final class Job {
        var task: Task<Void, Never>?
        var body: (any MacFileBody)?
    }

    private var jobs: [ObjectIdentifier: Job] = [:]
    private let gate = MacFileReadGate(limit: readLimit)
    private var facts: [String: (size: Int64, modified: Int64?, at: ContinuousClock.Instant)] = [:]
    private var forwardedPorts: Set<UInt16> = []

    /// What the handler did this page (tests, the corpus run, the log).
    struct Counts: Equatable {
        var requests = 0
        var served = 0
        var failed = 0
        var ranges = 0
        var resumed = 0
        var bytes: Int64 = 0
    }
    private(set) var counts = Counts()
    /// The Mac's refusal of the last page document that failed, by its page address: the tab's
    /// card words its code (`MacFileFailure`), which a navigation error may not carry back intact.
    private(set) var documentRefusal: (url: URL, refusal: MacFileRefusal)?

    init(reader: any MacFileReading, macID: String?) {
        self.reader = reader
        self.macID = macID
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        let job = Job()
        jobs[id] = job
        counts.requests += 1
        // task-owner: one request's read; `stop` (the page no longer wants it) cancels it
        job.task = Task { [weak self] in
            await self?.serve(urlSchemeTask, id: id)
            self?.jobs[id] = nil
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        guard let job = jobs.removeValue(forKey: ObjectIdentifier(urlSchemeTask)) else { return }
        job.task?.cancel()
        if let body = job.body {
            // task-owner: closing a stopped read's channel (its receive ends at once)
            Task { await body.cancel() }
        }
    }

    /// Still wanted by the page: every call to the task checks first (a call after `stop` raises).
    private func alive(_ id: ObjectIdentifier) -> Bool { jobs[id] != nil && !Task.isCancelled }

    // MARK: Serving

    private func serve(_ task: any WKURLSchemeTask, id: ObjectIdentifier) async {
        let request = task.request
        guard let url = request.url, var path = MacFileScheme.path(of: url) else {
            return fail(task, id: id, isDocument: true, url: request.url, MacFileRefusal(code: "bad_request", message: "Not a Mac file address."))
        }
        let isDocument = request.mainDocumentURL == url
        // A new read of the page: an older refusal no longer says why it fails.
        if isDocument { documentRefusal = nil }
        // Only a Mac file's own page reads Mac files: a web page in the tab (its frames, its
        // scripts) never does, whatever address it names.
        guard MacFileScheme.isPage(request.mainDocumentURL) else {
            return fail(task, id: id, isDocument: isDocument, url: url, MacFileRefusal(code: "forbidden", message: "Only a page from the Mac reads its files."))
        }
        // A folder's address opens its index.html, as a web server's would.
        if path.hasSuffix("/") { path += "index.html" }
        let range = MacFileScheme.ByteRange(header: request.value(forHTTPHeaderField: "Range"))
        if !isDocument {
            guard await gate.enter() else { return }
        }
        defer { if !isDocument { gate.leave() } }
        guard alive(id) else { return }
        do {
            try await read(task, id: id, url: url, path: path, range: range, isDocument: isDocument)
        } catch let refusal as MacFileRefusal where refusal.code == "bad_request" && !path.hasSuffix("/index.html") && range == nil {
            // A folder named like a page (`report.html/`), or a link to a folder: its index.html.
            do {
                try await read(task, id: id, url: url, path: path + "/index.html", range: nil, isDocument: isDocument)
            } catch {
                fail(task, id: id, isDocument: isDocument, url: url, refusal)
            }
        } catch {
            fail(task, id: id, isDocument: isDocument, url: url, error)
        }
    }

    /// Reads `path` (or its `range`) into the page; throws only before the page heard a response.
    private func read(_ task: any WKURLSchemeTask, id: ObjectIdentifier, url: URL, path: String,
                      range: MacFileScheme.ByteRange?, isDocument: Bool) async throws {
        let mime = MacFileScheme.mimeType(forPath: path)
        // The part to send: the whole file, or the range's bytes (a probe gives the size first).
        var start: Int64 = 0
        var count: Int64?
        var modified: Int64?
        if let range {
            counts.ranges += 1
            let fact = try await self.fact(path)
            guard let part = range.resolve(size: fact.size, cap: Self.rangeCap) else {
                guard alive(id) else { return }
                task.didReceive(HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1",
                                                headerFields: ["Content-Range": "bytes */\(fact.size)", "Accept-Ranges": "bytes"])!)
                task.didFinish()
                counts.failed += 1
                return
            }
            (start, count, modified) = (part.start, part.count, fact.modified)
        }
        var rewriter: MacFileAddressRewriter? = MacFileScheme.rewritesAddresses(mime) ? MacFileAddressRewriter() : nil
        // Markup, scripts and styles: a script's port is forwarded before the script runs.
        let scansPorts = MacFileScheme.rewritesAddresses(mime) && loopbackPorts != nil
        var scanTail = Data()
        var sent: Int64 = 0
        var responded = false
        var head = Data()
        var tries = 0
        var total: Int64 = 0
        /// The read in flight: closed whenever it ends, a failed one too (its channel goes).
        var current: (any MacFileBody)?

        func respond(size: Int64, tag: String?, modifiedAt: Int64?) {
            var headers = [
                "Content-Type": MacFileScheme.contentType(mime, head: head),
                "Accept-Ranges": "bytes",
                "Cache-Control": "no-cache",
            ]
            if let tag { headers["ETag"] = "\"\(tag)\"" }
            if let modifiedAt, modifiedAt > 0 {
                headers["Last-Modified"] = Self.httpDate(Date(timeIntervalSince1970: Double(modifiedAt) / 1000))
            }
            let length = count ?? (size - start)
            if range != nil {
                headers["Content-Range"] = "bytes \(start)-\(start + length - 1)/\(size)"
            }
            // A rewritten text's length is known only at its end.
            if rewriter == nil { headers["Content-Length"] = String(length) }
            task.didReceive(HTTPURLResponse(url: url, statusCode: range == nil ? 200 : 206, httpVersion: "HTTP/1.1", headerFields: headers)!)
            responded = true
        }

        func deliver(_ data: Data) async {
            var out = data
            if scansPorts {
                // With the end of the chunk before: an address cut between two chunks is seen.
                let ports = MacFileScheme.loopbackPorts(in: scanTail + data).subtracting(forwardedPorts)
                scanTail = Data(data.suffix(MacFileScheme.longestLoopbackAddress))
                if !ports.isEmpty, let forward = loopbackPorts {
                    forwardedPorts.formUnion(ports)
                    await forward(ports)
                }
            }
            if rewriter != nil { out = rewriter!.feed(out) }
            guard alive(id), !out.isEmpty else { return }
            task.didReceive(out)
            counts.bytes += Int64(out.count)
        }

        while true {
            let offset = start + sent
            let remaining = count.map { $0 - sent }
            do {
                let body = try await reader.open(path: path, macID: macID, offset: offset,
                                                 length: remaining, modified: offset > 0 ? modified : nil)
                current = body
                guard let job = jobs[id], alive(id) else {
                    await body.cancel()
                    return
                }
                job.body = body
                // The file changed under a read that already sent part of it: what was sent is
                // another file's. A first read (nothing sent) just starts at the file as it is.
                if sent > 0, let was = modified, let now = body.modified, was != now {
                    await body.cancel()
                    throw MacFileRefusal(code: "changed", message: "\((path as NSString).lastPathComponent) changed while it loaded.")
                }
                modified = body.modified ?? modified
                total = body.size
                // An older Mac sends from its start whatever was asked: skip to the part wanted.
                var skip = max(0, offset - body.offset)
                var left = remaining ?? max(0, body.size - offset)
                while left > 0, let chunk = try await body.next() {
                    guard alive(id) else {
                        await body.cancel()
                        return
                    }
                    var piece = chunk
                    if skip > 0 {
                        let dropped = min(Int64(piece.count), skip)
                        piece = piece.dropFirst(Int(dropped))
                        skip -= dropped
                        if piece.isEmpty { continue }
                    }
                    if Int64(piece.count) > left { piece = piece.prefix(Int(left)) }
                    left -= Int64(piece.count)
                    sent += Int64(piece.count)
                    if !responded {
                        head.append(piece)
                        // Text waits for its first bytes (its charset); the rest answer at once.
                        if MacFileScheme.isText(mime), head.count < 1024, left > 0 { continue }
                        respond(size: body.size, tag: body.tag, modifiedAt: body.modified)
                        let first = head
                        head = Data()
                        await deliver(first)
                    } else {
                        await deliver(Data(piece))
                    }
                }
                if left > 0 {
                    // The read ended short of the file (a link drop that closed it as `eof`).
                    await body.cancel()
                    throw MacFileRefusal(code: MacFileRefusal.stalled, message: "The Mac stopped sending \((path as NSString).lastPathComponent).")
                }
                await body.cancel()
                break
            } catch let refusal as MacFileRefusal where refusal.isTransient && tries < Self.resumeTries && alive(id) {
                await current?.cancel()
                current = nil
                tries += 1
                counts.resumed += 1
                log.info("mac file read resumes after \(refusal.code, privacy: .public) at \(sent) bytes (try \(tries))")
                continue
            } catch {
                await current?.cancel()
                current = nil
                guard responded else { throw error }
                guard alive(id) else { return }
                counts.failed += 1
                task.didFailWithError(error)
                return
            }
        }
        guard alive(id) else { return }
        if !responded {
            respond(size: total, tag: nil, modifiedAt: modified)
            if !head.isEmpty { await deliver(head) }
        }
        if rewriter != nil {
            let tail = rewriter!.finish()
            if !tail.isEmpty, alive(id) { task.didReceive(tail) }
        }
        guard alive(id) else { return }
        task.didFinish()
        counts.served += 1
    }

    /// A file's size and `modified` for a ranged read: a read of no bytes, kept a little while
    /// (a player asks for many parts of one file).
    private func fact(_ path: String) async throws -> (size: Int64, modified: Int64?) {
        if let fact = facts[path], fact.at.duration(to: .now) < Self.factsFor { return (fact.size, fact.modified) }
        var tries = 0
        while true {
            do {
                let body = try await reader.open(path: path, macID: macID, offset: 0, length: 0, modified: nil)
                await body.cancel()
                facts[path] = (body.size, body.modified, .now)
                return (body.size, body.modified)
            } catch let refusal as MacFileRefusal where refusal.isTransient && tries < Self.resumeTries && !Task.isCancelled {
                tries += 1
            }
        }
    }

    private func fail(_ task: any WKURLSchemeTask, id: ObjectIdentifier, isDocument: Bool, url: URL?, _ error: any Error) {
        guard alive(id) else { return }
        counts.failed += 1
        let refusal = error as? MacFileRefusal ?? MacFileRefusal(code: "io", message: error.localizedDescription)
        log.info("mac file read refused: \(refusal.code, privacy: .public) document=\(isDocument)")
        if isDocument || url == nil {
            // The tab's card says why (`MacAddressGuard`, `MacFileFailure`).
            if let url { documentRefusal = (url, refusal) }
            task.didFailWithError(Self.pageError(refusal, url: url))
            return
        }
        let body = Data(refusal.message.utf8)
        task.didReceive(HTTPURLResponse(url: url!, statusCode: refusal.httpStatus, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": "text/plain; charset=utf-8",
                                                       "Content-Length": String(body.count)])!)
        task.didReceive(body)
        task.didFinish()
    }

    /// The refusal a page document at `url` failed with, if it was the last one that did.
    func refusal(forPage url: URL) -> MacFileRefusal? {
        guard let documentRefusal, documentRefusal.url.absoluteString == url.absoluteString else { return nil }
        return documentRefusal.refusal
    }

    static let errorDomain = "dev.cmux.mobile.mac-file"

    /// The error a page's failed document carries: the Mac's code and sentence.
    static func pageError(_ refusal: MacFileRefusal, url: URL?) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: refusal.message, "code": refusal.code]
        if let url { info[NSURLErrorFailingURLErrorKey] = url }
        return NSError(domain: errorDomain, code: refusal.httpStatus, userInfo: info)
    }

    static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }
}

/// At most `limit` reads at once; the rest wait in order (a cancelled wait leaves the line).
@MainActor
final class MacFileReadGate {
    let limit: Int
    private(set) var running = 0
    private var waiting: [(id: UUID, resume: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = limit }

    var queued: Int { waiting.count }

    /// True once the read may go; false when its task was cancelled while it waited.
    func enter() async -> Bool {
        if running < limit {
            running += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { return continuation.resume(returning: false) }
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.drop(id) }
        }
    }

    func leave() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume.resume(returning: true)
        }
    }

    private func drop(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).resume.resume(returning: false)
    }
}
#endif
