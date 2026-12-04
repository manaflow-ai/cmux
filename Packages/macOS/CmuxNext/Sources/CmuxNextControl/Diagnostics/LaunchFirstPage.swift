public import Foundation

/// The first cmux page's own load times this launch (startup-tti), from inside the page: its navigation start
/// (`performance.timeOrigin`), its DOMContentLoaded (the navigation entry's `domContentLoadedEventStart`) and its first
/// contentful paint (the `first-contentful-paint` paint entry). The app asks the page once, when Chromium's first cmux
/// page's own document loaded and painted (its first-contentful-paint entry may still be on its way: ``script`` waits for
/// it), and marks each on the launch marks' clock. The
/// page's clock is the wall clock in milliseconds, as the marks' zero (`sysctl` `p_starttime`) is.
/// Leo, 2026-11-21: "you can build instrumentation if you havent already to properly measure each part of startup times."
public nonisolated struct LaunchFirstPage {
    public nonisolated init() {}
    public static let navigationStart = "first_page.navigation_start"
    public static let domContentLoaded = "first_page.dom_content_loaded"
    public static let firstContentfulPaint = "first_page.first_contentful_paint"

    /// The page's answer: `origin,dcl,fcp` in milliseconds, `origin` since 1970 and the other two since `origin`, -1
    /// for an entry the page does not have. Runs in an isolated world, which shares the frame's performance timeline.
    /// It waits, at most ``waitMs``, for the DOMContentLoaded and `first-contentful-paint` entries the page does not
    /// have yet: the app asks at the page's first paint, which can be a frame with no content (an empty root before
    /// its script renders), so read at once the paint entry is not in yet (headless Chrome 158, a page asked at its
    /// load event: `origin,12.4,-1` read at once, `origin,12.4,32` waited; benches-fresh, build 4584735850101: both
    /// rows None). The bound stays under the evaluation's own 5 s timeout (`CEFRuntime.evaluateTimeout`).
    public static let waitMs = 2_000
    public static let script = """
    new Promise((resolve) => {
      const p = performance;
      let fcp = -1, done = false, timer = 0;
      const dcl = () => { const n = p.getEntriesByType('navigation')[0]; return n && n.domContentLoadedEventStart > 0 ? n.domContentLoadedEventStart : -1; };
      const finish = () => { if (done) return; done = true; clearTimeout(timer); resolve([p.timeOrigin, dcl(), fcp].join(',')); };
      const check = () => { if (fcp > 0 && dcl() > 0) finish(); };
      try {
        const observer = new PerformanceObserver((list) => {
          const entry = list.getEntriesByName('first-contentful-paint')[0];
          if (entry) { fcp = entry.startTime; observer.disconnect(); check(); }
        });
        observer.observe({ type: 'paint', buffered: true });
      } catch (_) {}
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', () => setTimeout(check, 0), { once: true });
      timer = setTimeout(finish, \(waitMs));
      check();
    })
    """

    /// The launch marks `answer` (``script``'s) carries, each with when it happened; empty when it does not parse.
    /// An entry the page does not have, or a DOMContentLoaded that has not fired (0), is left out.
    public static func marks(_ answer: String) -> [(name: String, at: Date)] {
        let parts = answer.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 3, let origin = parts[0], origin.isFinite, origin > 0 else { return [] }
        var out = [(name: navigationStart, at: Date(timeIntervalSince1970: origin / 1_000))]
        for (name, offset) in [(domContentLoaded, parts[1]), (firstContentfulPaint, parts[2])] {
            if let offset, offset.isFinite, offset > 0 { out.append((name, Date(timeIntervalSince1970: (origin + offset) / 1_000))) }
        }
        return out
    }
}
