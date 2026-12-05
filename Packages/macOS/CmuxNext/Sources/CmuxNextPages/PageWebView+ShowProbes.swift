#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// The show probes of a traced page (debug only, and only when the trace was armed with `probes: true`): two readings of
/// when a page that was told visible put its first frame out, each written as one line of the trace's note with the mach
/// clock of the trace's origin, so the key, the marks and the probe share one table. Neither reads the glass: the display
/// recorder does; these say what Chromium believes it presented.
extension PageWebView {
    /// The page was told visible: starts both show probes when the trace asked for them.
    func startShowProbes() {
        guard ChatOpenTrace.shared.runsShowProbes, let session = chromiumSession else { return }
        PageScreencastProbe.start(on: session)
        readElementPresented()
    }

    /// The page was told hidden: puts the Element Timing probe's mark in the document now, so the page's first paint after
    /// the show is the mark's first paint (``readElementPresented()``).
    func placeElementProbe() {
        guard ChatOpenTrace.shared.runsShowProbes, chromiumSession != nil else { return }
        // task-owner: one debug insert of the probe's mark; ends with the page's answer
        // main-hop-allow: debug and bench traces armed with probes only: it awaits the page's answer and does no main-actor
        // work after it
        Task { @MainActor [weak self] in _ = await self?.callPageFunction(Self.elementProbePlace) }
    }

    /// Show probe (f), Element Timing: the presentation time of the first frame that painted the probe's mark (a one-pixel
    /// span with transparent text and a transparent text-shadow: Blink skips transparent text for Element Timing unless
    /// it has a shadow or a stroke). `renderTime` is Chromium's presentation feedback for that frame: on macOS a display
    /// time estimated at the GPU process's Core Animation commit (CVDisplayLink), coarsened to 4 ms. The page sends its age
    /// at the answer (`performance.now() - renderTime`), so no wall clock pairs the clocks.
    ///
    /// What it cannot see: the window server's own frame (the glass); a native cover over the page; whether the composer
    /// itself painted in that frame (the composer's node is not known to this probe, so no variant marks it). A mark
    /// placed while the page was not yet hidden can paint before the show: then no entry after `visibilitychange` is found
    /// and the line says so. A mark placed at the show (no hide seen while armed) adds a paint of its own and lands in the
    /// first frame after the script ran, an upper bound of the page's first frame.
    private func readElementPresented() {
        // task-owner: one debug read of the probe's entry; the page answers within 1.5 s
        // main-hop-allow: debug and bench traces armed with probes only: it awaits the page's answer, which no frame queue
        // can; its main-actor work is one mark and one note line, one time per show of the traced page
        Task { @MainActor [weak self] in
            guard let self, let answer = await self.callPageFunction(Self.elementProbeRead) as? [String: Any] else {
                return ChatOpenTrace.shared.probeLine("element timing: no answer from the page")
            }
            let age = (answer["age"] as? NSNumber)?.doubleValue ?? -1, placedAtShow = (answer["placedAtShow"] as? Bool) ?? false
            let reason = answer["reason"] as? String ?? ""
            if age >= 0 { ChatOpenTrace.shared.mark(.pageElementPresented, secondsAgo: age / 1000) }
            ChatOpenTrace.shared.probeLine("element timing: presented \(age >= 0 ? String(format: "%.1f ms ago", age) : "never (\(reason))"), "
                + "mark placed \(placedAtShow ? "at the show (upper bound)" : "while hidden")")
        }
    }

    private static let elementProbePlace = """
        document.getElementById("__cmuxShowProbe")?.remove();
        const mark = document.createElement("span");
        mark.id = "__cmuxShowProbe";
        mark.setAttribute("elementtiming", "cmux-show-probe");
        mark.textContent = "x";
        mark.style.cssText = "position:fixed;left:0;top:0;font-size:1px;line-height:1px;color:transparent;text-shadow:0 0 0 transparent;pointer-events:none";
        (document.body ?? document.documentElement).appendChild(mark);
        globalThis.__cmuxShowProbeHidden = document.visibilityState === "hidden";
        return true;
        """

    private static let elementProbeRead = """
        let mark = document.getElementById("__cmuxShowProbe"), placedAtShow = false;
        if (!mark || !globalThis.__cmuxShowProbeHidden) {
            mark?.remove();
            mark = document.createElement("span");
            mark.id = "__cmuxShowProbe";
            mark.setAttribute("elementtiming", "cmux-show-probe");
            mark.textContent = "x";
            mark.style.cssText = "position:fixed;left:0;top:0;font-size:1px;line-height:1px;color:transparent;text-shadow:0 0 0 transparent;pointer-events:none";
            (document.body ?? document.documentElement).appendChild(mark);
            placedAtShow = true;
        }
        const visibleAt = globalThis.__cmuxVisibleAt;
        const entry = await new Promise((done) => {
            const observer = new PerformanceObserver((list) => {
                const found = list.getEntries().find((e) => e.identifier === "cmux-show-probe" && (typeof visibleAt !== "number" || e.renderTime >= visibleAt));
                if (found) { observer.disconnect(); done(found); }
            });
            observer.observe({ type: "element", buffered: true });
            setTimeout(() => { observer.disconnect(); done(null); }, 1500);
        });
        const now = performance.now();
        mark.remove();
        globalThis.__cmuxShowProbeHidden = false;
        if (!entry) return { age: -1, placedAtShow, reason: "no entry after the show within 1.5 s" };
        if (!(entry.renderTime > 0)) return { age: -1, placedAtShow, reason: "renderTime 0" };
        return { age: now - entry.renderTime, placedAtShow };
        """
}

/// Show probe (e), a DevTools screencast of the page from its show: each frame Chromium's capturer sends (JPEG, quality
/// 30, at most 160 x 120) is acknowledged at once, and its ink is the share of pixels unlike the frame's top-left pixel
/// (the page ground) by more than 40 of 255 in a channel. Marks `page_screencast_ink` at the first frame with ink on
/// 0.1 percent of its pixels or more, at the frame's `monotonicTimestamp`: the capturer's reference time, the display
/// time Chromium expected for the frame it copied (base::TimeTicks, mach time, the trace's clock). Stops at that frame,
/// at a frame 1.5 s after the show, at the next show's probe, or with the page.
///
/// What it cannot see: the glass (the capturer copies the page's composited surface, not the window server's frame);
/// a native cover over the page; frames the capturer skipped (its own frame-rate floor and the frames in flight), so a
/// frame's "gap before" (more than 25 ms since the show or the frame before) says an earlier frame may have had ink and
/// the mark is an upper bound; the count of frames the page drew (not countable from a screencast). A first frame dated
/// before the show is the capturer's refresh of what the surface held then (flagged "before the show").
@MainActor final class PageScreencastProbe {
    private weak var session: PageChromiumSession?
    private let previous: ((PageChromiumEvent) -> Void)?
    private let shownAt = ProcessInfo.processInfo.systemUptime
    private var last: TimeInterval?
    private var frames: [String] = []
    private var stopped = false

    private init(session: PageChromiumSession) {
        self.session = session
        previous = session.page.onEvent
    }

    /// Starts a screencast of `session`'s page, after stopping the one before it. The probe takes the page's events
    /// first and gives every other event to the handler it replaced, which it puts back when it stops.
    static func start(on session: PageChromiumSession) {
        session.screencast?.stop(reason: "the next show")
        let probe = PageScreencastProbe(session: session)
        session.screencast = probe
        let previous = probe.previous
        session.page.onEvent = { [weak probe] event in
            if case .devTools(let json) = event, probe?.receive(json) == true { return }
            previous?(event)
        }
        let params: [String: any Sendable] = ["format": "jpeg", "quality": 30, "maxWidth": 160, "maxHeight": 120, "everyNthFrame": 1, "maxFramesInFlight": 30]
        _ = session.page.startDevTools("Page.startScreencast", params: params)
    }

    /// Handles one DevTools event of the page: true for the screencast's own events.
    private func receive(_ json: String) -> Bool {
        let method = DevToolsMessageHead(json: json).method
        guard method == "Page.screencastFrame" || method == "Page.screencastVisibilityChanged" else { return false }
        guard method == "Page.screencastFrame", !stopped, let session,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let params = object["params"] as? [String: Any], let id = params["sessionId"] as? Int else { return true }
        _ = session.page.startDevTools("Page.screencastFrameAck", params: ["sessionId": id])
        let time = ((params["metadata"] as? [String: Any])?["monotonicTimestamp"] as? NSNumber)?.doubleValue ?? 0
        let ink = (params["data"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap(Self.ink) ?? -1
        let gapBefore = time - (last ?? shownAt) > 0.025
        frames.append(String(format: "%+.1f ms ink %.4f%@%@", (time - shownAt) * 1000, ink, gapBefore ? " gap before" : "", time < shownAt ? " before the show" : ""))
        last = time
        if ink >= 0.001, time >= shownAt {
            ChatOpenTrace.shared.mark(.pageScreencastInk, atUptime: time)
            stop(reason: "the first frame with ink")
        } else if time - shownAt > 1.5 {
            stop(reason: "1.5 s without ink")
        }
        return true
    }

    /// Ends the screencast, puts the page's own event handler back, and writes the probe's line.
    func stop(reason: String) {
        guard !stopped else { return }
        stopped = true
        if let session, session.screencast === self {
            session.screencast = nil
            session.page.onEvent = previous
            _ = session.page.startDevTools("Page.stopScreencast", params: [:])
        }
        let now = ProcessInfo.processInfo.systemUptime
        ChatOpenTrace.shared.probeLine("screencast from the show at uptime \(String(format: "%.4f", shownAt)), stopped at "
            + "\(String(format: "%+.1f ms", (now - shownAt) * 1000)) (\(reason)): \(frames.count) frames [\(frames.joined(separator: ", "))]; "
            + "frames the page drew: not countable")
    }

    /// The share of `jpeg`'s pixels unlike its top-left pixel by more than 40 of 255 in a channel; nil when it does not decode.
    private static func ink(_ jpeg: Data) -> Double? {
        guard let rep = NSBitmapImageRep(data: jpeg), rep.pixelsWide > 0, rep.pixelsHigh > 0, rep.samplesPerPixel >= 3 else { return nil }
        var ground = [Int](repeating: 0, count: rep.samplesPerPixel), pixel = ground
        rep.getPixel(&ground, atX: 0, y: 0)
        var inked = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                rep.getPixel(&pixel, atX: x, y: y)
                if (0..<3).contains(where: { abs(pixel[$0] - ground[$0]) > 40 }) { inked += 1 }
            }
        }
        return Double(inked) / Double(rep.pixelsWide * rep.pixelsHigh)
    }
}
#endif
