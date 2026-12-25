import Foundation

extension CEFRuntime {
    private static let bundledFallbackPrefixes: Set<Substring> = ["__shared", "locales", "pane-locales"]

    /// Answers a cmux page's request for one of its dynamic paths (PAGE_RESOURCE): the tab's
    /// ``CEFTab/pageResources``, else the registered first-party fallback or a 404. Chromium waits for the answer, so every request gets one.
    /// `range` is the request's `Range` header (a video's byte range).
    func answerPageResource(token: Int32, url: String, range: String?, tab: CEFTab?) {
        guard let parsed = URL(string: url) else {
            respond(token: token, with: .notFound)
            return
        }
        let live = livePages
        let firstComponent = parsed.path.split(separator: "/").first
        let bundledFallback = !live && firstComponent.map(Self.bundledFallbackPrefixes.contains) == true
        let answer = bundledFallback ? nil : tab?.pageResources
        let fallback = liveFallback
        // Outside the live loop, the shim's document and imports must use its bundled tree (and
        // active language pack for split web locale scripts).
        // What the tab holds ready answers in this turn: no main-actor task queued behind a busy launch.
        if !bundledFallback, let ready = tab?.readyPageResource?(parsed) {
            respond(token: token, with: ready)
            return
        }
        // A read the tab runs off the main actor (a video's byte range) answers from its own task:
        // the shim's respond is guarded by its own lock, so no main-thread turn sits between
        // Chromium's request and its bytes.
        if !bundledFallback, let shim, let read = tab?.detachedPageResource?(parsed, range) {
            // task-owner: one off-main read per request; a request the page cancelled is answered into nothing
            Task.detached(priority: .high) { Self.respond(shim: shim, token: token, with: await read()) }
            return
        }
        // task-owner: one generated file per request; a request the page cancelled is answered into nothing
        Task { @MainActor [weak self] in
            let response: CEFPageResponse
            if let answer { response = await answer(parsed, range) }
            else { response = await fallback?(parsed, range, live) ?? .notFound }
            self?.respond(token: token, with: response)
        }
    }

    /// Whether this shim can serve the live web loop to Chromium pages (fork shim with
    /// `cmux_shim_page_scheme_set_live`).
    public var servesLivePages: Bool { shim?.pageSchemeSetLive != nil && shim?.pageResourceRespondPage != nil }

    /// Sends every first-party page file to the page host (`live`), so a page's own
    /// ``CEFTab/pageResources`` answers it from the live web loop, or back to the page folders.
    /// Returns whether the shim took it.
    /// Before the shim loads, the wish is kept and applied when it does (``applyLivePages()``), and
    /// the answer is true: the shim ships with this app, so it serves live pages.
    @discardableResult
    func setLivePages(_ live: Bool) -> Bool {
        livePages = live
        guard let shim else { return true }
        guard servesLivePages, let set = shim.pageSchemeSetLive else { return false }
        set(live ? 1 : 0)
        return true
    }

    /// Applies the kept ``setLivePages(_:)`` wish once the shim has loaded.
    func applyLivePages() {
        if livePages { setLivePages(true) }
    }

    private func respond(token: Int32, with response: CEFPageResponse) {
        guard let shim else { return }
        Self.respond(shim: shim, token: token, with: response)
    }

    /// Answers `token` through `shim`, from any thread: the shim's respond takes its own lock.
    nonisolated private static func respond(shim: CEFShimLibrary, token: Int32, with response: CEFPageResponse) {
        if let csp = response.csp, let respondPage = shim.pageResourceRespondPage {
            let headers = response.rangeHeaders.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
            _ = response.body.withUnsafeBytes { bytes in
                respondPage(token, Int32(response.status), response.mimeType, headers, csp, bytes.baseAddress, bytes.count)
            }
            return
        }
        guard !response.rangeHeaders.isEmpty else {
            _ = response.body.withUnsafeBytes { bytes in
                shim.pageResourceRespond(token, Int32(response.status), response.mimeType, bytes.baseAddress, bytes.count)
            }
            return
        }
        let headers = response.rangeHeaders.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        _ = response.body.withUnsafeBytes { bytes in
            shim.pageResourceRespondRanged(token, Int32(response.status), response.mimeType, headers, bytes.baseAddress, bytes.count)
        }
    }
}
