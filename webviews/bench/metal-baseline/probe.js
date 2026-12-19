// l10n-allow-file: benchmark probe, not shipped UI.
// The transcript baseline's page-side probe, injected at document start in every engine (WKWebView user script,
// Playwright init script). It reads the production pane's DOM only (.acpmux-scroll, .acpmux-row with aria-posinset /
// aria-setsize), so it measures the shipped transcript as drawn:
//   __mb.firstFrame    resolves once the newest row is mounted, in the viewport, and its frame has rendered:
//                      { ms } since navigation start (time to first transcript frame).
//   __mb.fling(opts)   scrolls the transcript at `velocity` px/s (scrollTop set in each animation frame, the step
//                      from the frame's own time, so a dropped frame moves farther) up or down for at most `maxMs`;
//                      per frame: interval, viewport px no mounted row covers after the frame rendered (blank).
//   __mb.watch(opts)   the same frames without scrolling for `ms` (streaming): plus the gap under the newest row
//                      (pinned) or how far a row read at the viewport's middle moved (reading: anchor stability).
// A frame's coverage is read after it renders (a task posted from its animation-frame callback), as
// bench/scrollCoverage.ts reads it.
(() => {
  if (window.__mb) return;
  const M = (window.__mb = {});
  const scroller = () => document.querySelector(".acpmux-scroll");
  const afterFrame = (then) => {
    const channel = new MessageChannel();
    channel.port1.onmessage = () => {
      channel.port1.close();
      then();
    };
    channel.port2.postMessage(null);
  };
  const rowsOf = (s) =>
    [...s.querySelectorAll(".acpmux-row")].map((row) => ({
      row,
      index: Number(row.getAttribute("aria-posinset")),
      size: Number(row.getAttribute("aria-setsize")),
      box: row.getBoundingClientRect(),
    }));
  /// Viewport px no mounted row covers (scrollCoverage.ts's rule: runs of consecutive rows; the room after the
  /// final row does not count while the final row shows).
  M.uncovered = () => {
    const s = scroller();
    if (!s) return { missing: -1, rows: 0 };
    const thread = s.querySelector(".acpmux-thread");
    const padding = thread ? Number.parseFloat(getComputedStyle(thread).paddingTop) || 0 : 0;
    const view = s.getBoundingClientRect();
    const top = view.top + s.clientTop + Math.max(0, padding - s.scrollTop);
    let bottom = Math.min(view.top + s.clientTop + s.clientHeight, view.top + s.clientTop + s.scrollHeight - s.scrollTop);
    const rows = rowsOf(s).sort((a, b) => a.index - b.index);
    // The pane leaves aria-setsize 0 while older history is paged: the final row is then the highest-numbered
    // mounted row when the scroller is at its bottom.
    const atBottom = s.scrollHeight - s.scrollTop - s.clientHeight <= 2;
    const finalRow = rows.find((r) => r.index > 0 && r.index === r.size) ?? (atBottom ? rows.at(-1) : undefined);
    if (finalRow && finalRow.box.bottom > top && finalRow.box.top < bottom) bottom = Math.min(bottom, finalRow.box.bottom);
    const runs = [];
    rows.forEach((r, at) => {
      if (at > 0 && r.index === rows[at - 1].index + 1) runs.at(-1).bottom = Math.max(runs.at(-1).bottom, r.box.bottom);
      else runs.push({ top: r.box.top, bottom: r.box.bottom });
    });
    runs.sort((a, b) => a.top - b.top);
    let coveredTo = top;
    let missing = 0;
    for (const run of runs) {
      if (run.bottom <= coveredTo || run.top >= bottom) continue;
      missing += Math.max(0, run.top - coveredTo);
      coveredTo = Math.max(coveredTo, Math.min(bottom, run.bottom));
    }
    missing += Math.max(0, bottom - coveredTo);
    return { missing, rows: rows.length };
  };
  const newestShown = () => {
    const s = scroller();
    if (!s) return false;
    const view = s.getBoundingClientRect();
    const rows = rowsOf(s).sort((a, b) => a.index - b.index);
    const atBottom = s.scrollHeight - s.scrollTop - s.clientHeight <= 2;
    const last = rows.find((r) => r.index > 0 && r.index === r.size) ?? (atBottom ? rows.at(-1) : undefined);
    return !!last && last.box.bottom > view.top && last.box.top < view.bottom && last.box.height > 0;
  };
  M.firstFrame = new Promise((resolve) => {
    const look = () =>
      requestAnimationFrame(() =>
        afterFrame(() => {
          if (newestShown()) resolve({ ms: performance.now(), rows: document.querySelectorAll(".acpmux-row").length });
          else look();
        }),
      );
    look();
  });
  M.state = () => {
    const s = scroller();
    return s
      ? { top: s.scrollTop, height: s.scrollHeight, client: s.clientHeight, rows: document.querySelectorAll(".acpmux-row").length }
      : null;
  };
  M.toBottom = () => {
    const s = scroller();
    s.scrollTop = s.scrollHeight;
  };
  /// Frames until the scroll position and height hold for `still` frames (at most `maxMs`).
  M.settle = (still = 20, maxMs = 15000) =>
    new Promise((resolve) => {
      const s = scroller();
      let last = "";
      let held = 0;
      const t0 = performance.now();
      const tick = () => {
        const now = `${s.scrollTop}|${s.scrollHeight}`;
        held = now === last ? held + 1 : 0;
        last = now;
        if (held >= still || performance.now() - t0 > maxMs) resolve({ ms: performance.now() - t0, held: held >= still });
        else requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
    });
  M.fling = ({ velocity = 24000, dir = "up", maxMs = 15000, restFrames = 90 }) =>
    new Promise((resolve) => {
      const s = scroller();
      const out = { intervals: [], missing: [], distance: 0, stalled: 0, reachedEnd: false, ms: 0, probeMs: 0 };
      let last = 0;
      let t0 = 0;
      let still = 0;
      let lastHeight = s.scrollHeight;
      const atEnd = () =>
        dir === "up" ? s.scrollTop <= 0 : s.scrollTop >= s.scrollHeight - s.clientHeight - 1;
      const tick = (t) => {
        if (!t0) t0 = t;
        const dt = last ? Math.min(t - last, 100) : 1000 / 120;
        if (last) out.intervals.push(t - last);
        last = t;
        const before = s.scrollTop;
        if (atEnd()) {
          // At the end of what is loaded: older pages may still arrive (the height grows); count the wait.
          still = s.scrollHeight === lastHeight ? still + 1 : 0;
          out.stalled += 1;
        } else still = 0;
        lastHeight = s.scrollHeight;
        const delta = (dir === "up" ? -1 : 1) * velocity * (dt / 1000);
        // Each frame of a trackpad fling arrives as a wheel event: the pane's user-scroll intent
        // (conversation/userScroll.ts) then reads the motion as the reader's, as it does in the app.
        s.dispatchEvent(new WheelEvent("wheel", { deltaY: delta, bubbles: true, cancelable: true }));
        s.scrollTop = before + delta;
        out.distance += Math.abs(s.scrollTop - before);
        afterFrame(() => {
          const p0 = performance.now();
          out.missing.push(Math.round(M.uncovered().missing));
          out.probeMs += performance.now() - p0;
        });
        if (still >= restFrames) {
          out.reachedEnd = true;
          out.stalled -= restFrames;
        }
        if (out.reachedEnd || t - t0 >= maxMs) {
          out.ms = t - t0;
          afterFrame(() => resolve(out));
        } else requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
    });
  M.watch = ({ ms = 10000, mode = "pinned" }) =>
    new Promise((resolve) => {
      // The scroller is read again each frame: the pane may replace it (a new turn), and a stale node reads still.
      let s = scroller();
      const out = { intervals: [], missing: [], gaps: [], anchorMoves: [], anchorDrift: 0, scrollMoves: 0, scrollTravel: 0, lastText: [], ms: 0 };
      let lastTop = s.scrollTop;
      // Reading: the row at the viewport's middle, and where its top sits.
      let anchor = null;
      let anchorId = null;
      let anchorTop = 0;
      if (mode === "reading") {
        const view = s.getBoundingClientRect();
        const mid = view.top + view.height / 2;
        const hit = rowsOf(s).find((r) => r.box.top <= mid && r.box.bottom >= mid);
        if (hit) {
          anchor = hit.row;
          anchorId = hit.row.getAttribute("data-row-id");
          anchorTop = hit.box.top;
        }
      }
      let last = 0;
      let t0 = 0;
      let lastAnchorTop = anchorTop;
      const tick = (t) => {
        if (!t0) t0 = t;
        if (last) out.intervals.push(t - last);
        last = t;
        afterFrame(() => {
          const now = scroller();
          if (now && now !== s) {
            out.scrollerReplaced = (out.scrollerReplaced ?? 0) + 1;
            s = now;
            lastTop = s.scrollTop;
          }
          out.missing.push(Math.round(M.uncovered().missing));
          if (Math.abs(s.scrollTop - lastTop) > 0.5) {
            out.scrollMoves += 1;
            out.scrollTravel += Math.abs(s.scrollTop - lastTop);
          }
          lastTop = s.scrollTop;
          if (mode === "pinned") {
            out.gaps.push(Math.round(s.scrollHeight - s.scrollTop - s.clientHeight));
            // Is the streamed reply's newest text on screen? The last mounted row's bottom against the viewport.
            const view = s.getBoundingClientRect();
            const rows = rowsOf(s).sort((a, b) => a.index - b.index);
            const last = rows.at(-1);
            if (last) out.lastText.push(Math.round(last.box.bottom - view.bottom));
          }
          else if (anchor) {
            if (!anchor.isConnected && anchorId) anchor = s.querySelector(`[data-row-id="${CSS.escape(anchorId)}"]`) ?? anchor;
            const top = anchor.isConnected ? anchor.getBoundingClientRect().top : Number.NaN;
            const move = top - lastAnchorTop;
            if (Number.isFinite(move) && Math.abs(move) > 1) out.anchorMoves.push(Math.round(move * 10) / 10);
            if (Number.isFinite(top)) out.anchorDrift = Math.max(out.anchorDrift, Math.abs(top - anchorTop));
            else out.anchorLost = true;
            lastAnchorTop = top;
          }
        });
        if (t - t0 >= ms) {
          out.ms = t - t0;
          afterFrame(() => resolve(out));
        } else requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
    });
  /// Scrolls up from where the transcript is, a viewport at a time (at most `pages`), until a mounted row
  /// matching `selector` (and holding `text`, when given) shows; puts it near the viewport's top.
  M.reveal = async (selector, text, pages = 200) => {
    const s = scroller();
    const frame = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    for (let page = 0; page <= pages; page++) {
      const hit = [...s.querySelectorAll(selector)].reverse().find((node) => !text || node.textContent.includes(text));
      if (hit) {
        const row = hit.closest(".acpmux-row") || hit;
        s.scrollTop += row.getBoundingClientRect().top - s.getBoundingClientRect().top - 24;
        await frame();
        return true;
      }
      s.scrollTop -= s.clientHeight * 0.8;
      await frame();
      await new Promise((r) => setTimeout(r, 60));
    }
    return false;
  };
  /// Media helper: scrolls up a page at a time until `want` (a selector) shows, clicking each folded turn
  /// (`.cv-worked[aria-expanded=false]`) it passes when `unfold`; then clicks `click` inside the found row if
  /// given; puts the row near the viewport's top. Returns what it found.
  M.find = async ({ want, text = "", unfold = false, click = "", pages = 300 }) => {
    const s = scroller();
    const frames = (n) => new Promise((r) => { const f = () => (n-- <= 0 ? r() : requestAnimationFrame(f)); f(); });
    const visible = (node) => {
      const box = node.getBoundingClientRect();
      const view = s.getBoundingClientRect();
      return box.bottom > view.top && box.top < view.bottom;
    };
    for (let page = 0; page <= pages; page++) {
      const hit = [...s.querySelectorAll(want)].reverse().find((node) => !text || node.textContent.includes(text));
      if (hit) {
        const row = hit.closest(".acpmux-row") || hit;
        if (click) {
          const target = row.querySelector(click);
          if (target) {
            target.click();
            await frames(30);
          }
        }
        s.scrollTop += row.getBoundingClientRect().top - s.getBoundingClientRect().top - 24;
        await frames(20);
        return { found: true, page };
      }
      if (unfold) {
        const folds = [...s.querySelectorAll('.cv-worked[aria-expanded="false"]')].filter(visible);
        if (folds.length) {
          folds.forEach((fold) => fold.click());
          await frames(20);
          continue;
        }
      }
      s.scrollTop -= s.clientHeight * 0.8;
      await frames(3);
      await new Promise((r) => setTimeout(r, 40));
    }
    return { found: false };
  };
  // Frames from document start until `stopOpen` (at most 60 s): the open phase's frame times.
  const open = { intervals: [], on: true };
  let openLast = 0;
  const openTick = (t) => {
    if (openLast) open.intervals.push(t - openLast);
    openLast = t;
    if (open.on && open.intervals.length < 7200) requestAnimationFrame(openTick);
  };
  requestAnimationFrame(openTick);
  M.stopOpen = () => {
    open.on = false;
    return open.intervals;
  };
})();
