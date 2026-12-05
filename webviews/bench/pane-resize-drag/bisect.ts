// l10n-allow-file: bench output labels, not shipped UI.
// Bisect of the whole-view resize cost in WebKit (pane-resize-drag.bench.ts --bisect). Measure only.
//
// pane-resize-drag --driver=viewport reads p95 ~100 ms in WebKit beside a 700-turn chat, while the
// same sweep over an empty page reads 18 ms and --driver=root (the transcript's box narrowed in the
// page) reads 17 ms. This runs the viewport sweep once per arm, each arm with one suspect knocked
// out by an injected style, a stylesheet rewrite or a script switch, and prints one line per arm:
//   RESIZE_BISECT arm=... frames= p50= p95= max= over50= ...
//
// Honest numbers: every frame records window.innerWidth, and each line carries how many widths the
// runner set, how many distinct widths the page saw, the narrowest it saw and the width it ended
// at. An arm whose page never reached the narrow width, or did not end wide, is marked sizes=BAD.
// The empty-page control runs in the same loop (arm `empty-page`), with the same record.
//
// Arms are interleaved on one page per pass (control first, last, and between), so host load hits
// each alike; an arm that rewrites the stylesheets cannot be undone and runs on a page of its own,
// after that page's own control drag. --passes (default 3) pages are measured; spread is per arm.
//
// The split of a frame, as far as WebKit lets a page see it (no long-animation-frame there):
//   gap     rAF to rAF
//   work    rAF callback start to a task posted from it (script + style + layout + paint record)
//   raf/ro/resize/timer  script time inside each kind of callback (wrapped before the page loads)
//   forced  time inside layout-forcing reads (offsetHeight, getBoundingClientRect, ...) and how many
//   render  work - raf - (ro, which runs inside the rendering step, is reported apart)
//   idle    gap - work: the page's main thread was free; the frame waited on the engine
// The wrappers that time reads cost a little, so they are on only in the `probe` pass, never in the
// arms' numbers. Each arm also gets a forced style+layout time for one width step (root narrowed
// 7 px, as --driver=root does), so layout can be told from paint.
//
//   bun bench/pane-resize-drag.bench.ts --bisect [--turns=700] [--passes=3] [--arms=a,b] [--out=DIR]
/// <reference types="bun" />
import fs from "node:fs";
import path from "node:path";
import type { Page } from "playwright";
import { webkit, chromium } from "../browsers";
import { buildLabel, gotoBenchPage, requireProductionReact, serveBenchPage } from "../support/benchPage";

const flag = (name: string): string | undefined => {
  const hit = process.argv.slice(2).find((arg) => arg === `--${name}` || arg.startsWith(`--${name}=`));
  if (hit === undefined) return undefined;
  return hit.includes("=") ? hit.slice(hit.indexOf("=") + 1) : "";
};
const TURNS = Number(flag("turns") || 700);
const PASSES = Number(flag("passes") || 3);
const ENGINE = flag("engines") || "webkit";
const ONLY = (flag("arms") || "").split(",").filter(Boolean);
const OUT = flag("out") || process.env.FAST_CHECKS_OUT || "/tmp/pane-resize-drag";
const WIDE = 900;
const NARROW = 320;
const HEIGHT = 900;

// The drag of pane-resize-drag.bench.ts (its SCRIPT), so an arm's line compares with that bench's.
const mid = Math.round(WIDE - (WIDE - NARROW) * 0.48);
const SCRIPT: { kind: "hold" | "move"; ms: number; to: number }[] = [
  { kind: "hold", ms: 300, to: WIDE },
  { kind: "move", ms: 500, to: mid },
  { kind: "hold", ms: 200, to: mid },
  { kind: "move", ms: 700, to: NARROW },
  { kind: "hold", ms: 300, to: NARROW },
  { kind: "move", ms: 400, to: NARROW + 60 },
  { kind: "move", ms: 250, to: NARROW + 10 },
  { kind: "hold", ms: 150, to: NARROW + 10 },
  { kind: "move", ms: 800, to: WIDE },
  { kind: "hold", ms: 700, to: WIDE },
];
const PLACED = (() => {
  let start = 0;
  let from = WIDE;
  return SCRIPT.map((seg) => {
    const placed = { ...seg, start, end: start + seg.ms, from };
    start += seg.ms;
    from = seg.to;
    return placed;
  });
})();
const TOTAL_MS = PLACED.at(-1)!.end;
const PREROLL_MS = PLACED[0]!.end;
function widthAt(ms: number): number {
  const seg = PLACED.find((one) => ms < one.end) ?? PLACED.at(-1)!;
  if (seg.kind === "hold") return seg.to;
  const t = Math.min(1, Math.max(0, (ms - seg.start) / seg.ms));
  return Math.round(seg.from + (seg.to - seg.from) * t);
}

// ---- arms ---------------------------------------------------------------------------------------

type Arm = {
  name: string;
  /// Injected while the arm runs.
  css?: string;
  /// A switch the init script reads (window.__bisect).
  sw?: "roOff" | "resizeOff";
  /// Rewrites the page's stylesheets (cannot be undone: the arm gets a page of its own).
  sheets?: "viewport-units" | "media-width" | "both";
  /// Freezes width media queries at their answer at the wide size while the arm runs (undone after):
  /// "*" every one, else the one media text.
  media?: string;
  /// Adds breakpoints that style nothing: `@media (max-width: N)` over a class no element has.
  inert?: number[];
  /// What the arm's style must match for the arm to mean anything (counted, printed as n=).
  probe?: string;
};
const ALL = "*,*::before,*::after";
const ARMS: Arm[] = [
  { name: "control" },
  // Regions.
  { name: "root-hidden", css: "#root{display:none!important}", probe: "#root" },
  { name: "scroller-hidden", css: ".acpmux-scroll{display:none!important}", probe: ".acpmux-scroll" },
  { name: "thread-hidden", css: ".acpmux-thread{display:none!important}", probe: ".acpmux-thread" },
  { name: "rows-emptied", css: ".acpmux-row>*{display:none!important}", probe: ".acpmux-row" },
  { name: "minimap-hidden", css: ".acpmux-minimap{display:none!important}", probe: ".acpmux-minimap" },
  {
    name: "composer-hidden",
    css: ".acpmux-composer,[class*='composer']{display:none!important}",
    probe: ".acpmux-composer,[class*='composer']",
  },
  {
    name: "chrome-hidden",
    css: "[class*='sidebar'],[class*='titlebar'],.acpmux-header,[class*='acpmux-header']{display:none!important}",
    probe: "[class*='sidebar'],[class*='titlebar'],.acpmux-header,[class*='acpmux-header']",
  },
  {
    name: "code-md-hidden",
    css: ".acpmux-row pre,.acpmux-row table,.acpmux-row [class*='cv-codeblock'],.acpmux-row [class*='diff']{display:none!important}",
    probe: ".acpmux-row pre,.acpmux-row table,.acpmux-row [class*='cv-codeblock'],.acpmux-row [class*='diff']",
  },
  // Containment forced on rows.
  { name: "rows-contain-strict", css: ".acpmux-row{contain:layout style paint!important}", probe: ".acpmux-row" },
  {
    name: "rows-content-visibility",
    css: ".acpmux-row{content-visibility:auto!important;contain-intrinsic-size:auto 120px!important}",
    probe: ".acpmux-row",
  },
  { name: "no-container-queries", css: `${ALL}{container-type:normal!important}` },
  // Paint effects.
  {
    name: "no-backdrop-filter",
    css: `${ALL}{-webkit-backdrop-filter:none!important;backdrop-filter:none!important}`,
  },
  { name: "no-filter", css: `${ALL}{filter:none!important}` },
  { name: "no-box-shadow", css: `${ALL}{box-shadow:none!important;text-shadow:none!important}` },
  {
    name: "no-mask",
    css: `${ALL}{-webkit-mask:none!important;mask:none!important;-webkit-mask-image:none!important;mask-image:none!important}`,
  },
  { name: "no-sticky", css: "[data-bisect-sticky]{position:relative!important}", probe: "[data-bisect-sticky]" },
  { name: "no-radius-clip", css: `${ALL}{border-radius:0!important}`, probe: "[data-bisect-clip]" },
  {
    name: "no-layers",
    css: `${ALL}{will-change:auto!important;isolation:auto!important;mix-blend-mode:normal!important}`,
  },
  {
    name: "no-paint-effects",
    css: `${ALL}{-webkit-backdrop-filter:none!important;backdrop-filter:none!important;filter:none!important;box-shadow:none!important;text-shadow:none!important;-webkit-mask:none!important;mask:none!important;-webkit-mask-image:none!important;mask-image:none!important;border-radius:0!important;will-change:auto!important;isolation:auto!important}`,
  },
  // Text.
  {
    name: "system-font",
    css: `${ALL}{font-family:system-ui,sans-serif!important;font-feature-settings:normal!important;font-variation-settings:normal!important}`,
  },
  { name: "nowrap", css: ".acpmux-row,.acpmux-row *{white-space:nowrap!important}", probe: ".acpmux-row" },
  { name: "text-invisible", css: ".acpmux-row,.acpmux-row *{color:transparent!important}", probe: ".acpmux-row" },
  // Motion.
  { name: "no-animation", css: `${ALL}{animation:none!important;transition:none!important}` },
  // Script.
  { name: "ro-callbacks-dropped", sw: "roOff" },
  { name: "resize-listeners-dropped", sw: "resizeOff" },
  // The viewport itself (what --driver=root never changes): units and media queries.
  { name: "no-viewport-units", sheets: "viewport-units" },
  { name: "no-media-width", media: "*" },
  // Whether a media query that flips costs a frame even when its rules match nothing: every width
  // query frozen, then 28 breakpoints (340..880 px) over a class no element has.
  { name: "inert-breakpoints(media-frozen)", media: "*", inert: Array.from({ length: 28 }, (_, i) => 340 + i * 20) },
  { name: "one-inert-breakpoint(media-frozen)", media: "*", inert: [600] },
];

// ---- in the page --------------------------------------------------------------------------------

type Frame = {
  t: number;
  w: number;
  work: number;
  raf: number;
  ro: number;
  roN: number;
  roEntries: number;
  rz: number;
  rzN: number;
  timer: number;
  forced: number;
  forcedN: number;
};
type Run = { frames: Frame[]; entryTypes: string[]; loaf: { duration: number; render: number; layout: number }[] };

/// Before the page's own code: counts ResizeObserver callbacks and resize listeners, and times them
/// (and, with `deep`, every frame callback, timer and layout-forcing read).
function installProbes(deep: boolean): void {
  const b = {
    roOff: false,
    resizeOff: false,
    ro: 0,
    roN: 0,
    roEntries: 0,
    rz: 0,
    rzN: 0,
    raf: 0,
    timer: 0,
    forced: 0,
    forcedN: 0,
    depth: 0,
  };
  (window as unknown as { __bisect: typeof b }).__bisect = b;
  const timed = <A extends unknown[]>(fn: (...args: A) => unknown, into: "ro" | "rz" | "raf" | "timer") =>
    function (this: unknown, ...args: A) {
      const outer = b.depth > 0;
      b.depth += 1;
      const start = performance.now();
      try {
        return fn.apply(this, args);
      } finally {
        b.depth -= 1;
        // Nested callbacks (a flushSync inside an observer) count once, in the outer one.
        if (!outer) b[into] += performance.now() - start;
      }
    };
  const NativeRO = window.ResizeObserver;
  window.ResizeObserver = class extends NativeRO {
    constructor(callback: ResizeObserverCallback) {
      const run = timed(callback as (...args: unknown[]) => unknown, "ro");
      super((entries, observer) => {
        b.roN += 1;
        b.roEntries += entries.length;
        if (b.roOff) return;
        run(entries, observer);
      });
    }
  };
  const add = window.addEventListener.bind(window);
  window.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
    if (type !== "resize" || typeof listener !== "function") return add(type, listener, options as never);
    const run = timed(listener as (...args: unknown[]) => unknown, "rz");
    return add(
      type,
      (event: Event) => {
        b.rzN += 1;
        if (b.resizeOff) return;
        run(event);
      },
      options as never,
    );
  }) as typeof window.addEventListener;
  if (!deep) return;
  const raf = window.requestAnimationFrame.bind(window);
  (window as unknown as { __bisectRaf: typeof requestAnimationFrame }).__bisectRaf = raf;
  window.requestAnimationFrame = (callback) => raf(timed(callback as (...args: unknown[]) => unknown, "raf") as never);
  const st = window.setTimeout.bind(window);
  window.setTimeout = ((handler: unknown, ms?: number, ...rest: unknown[]) =>
    st(
      typeof handler === "function" ? timed(handler as (...args: unknown[]) => unknown, "timer") : (handler as never),
      ms,
      ...rest,
    )) as never;
  const read = (proto: object, name: string) => {
    const desc = Object.getOwnPropertyDescriptor(proto, name);
    if (!desc) return;
    const wrap = (fn: (...args: unknown[]) => unknown) =>
      function (this: unknown, ...args: unknown[]) {
        const start = performance.now();
        try {
          return fn.apply(this, args);
        } finally {
          b.forced += performance.now() - start;
          b.forcedN += 1;
        }
      };
    if (desc.get) Object.defineProperty(proto, name, { ...desc, get: wrap(desc.get as never) as never });
    else if (typeof desc.value === "function") Object.defineProperty(proto, name, { ...desc, value: wrap(desc.value) });
  };
  for (const name of ["offsetWidth", "offsetHeight", "offsetTop", "offsetLeft", "offsetParent"])
    read(HTMLElement.prototype, name);
  for (const name of [
    "clientWidth",
    "clientHeight",
    "scrollWidth",
    "scrollHeight",
    "scrollTop",
    "scrollLeft",
    "getBoundingClientRect",
    "getClientRects",
  ])
    read(Element.prototype, name);
  read(Range.prototype, "getBoundingClientRect");
  read(Range.prototype, "getClientRects");
  read(window, "getComputedStyle");
}

/// Records every frame until `total` ms passed. Returns at once; window.__bisectRun resolves.
function startRecording(total: number): void {
  type B = Record<"ro" | "roN" | "roEntries" | "rz" | "rzN" | "raf" | "timer" | "forced" | "forcedN", number>;
  const win = window as unknown as { __bisect?: B; __bisectRun?: Promise<Run> };
  const b = win.__bisect;
  const types: string[] =
    (PerformanceObserver as unknown as { supportedEntryTypes?: string[] }).supportedEntryTypes ?? [];
  const loafRaw: PerformanceEntry[] = [];
  let observer: PerformanceObserver | undefined;
  if (types.includes("long-animation-frame")) {
    observer = new PerformanceObserver((found) => loafRaw.push(...found.getEntries()));
    observer.observe({ type: "long-animation-frame", buffered: false });
  }
  const frames: Frame[] = [];
  const channel = new MessageChannel();
  const pending: (() => void)[] = [];
  channel.port1.onmessage = () => pending.shift()?.();
  const snap = () => (b ? { ...b } : undefined);
  // The native one: this bench's own frame callback is not the page's script.
  const raf =
    (window as unknown as { __bisectRaf?: typeof requestAnimationFrame }).__bisectRaf ??
    requestAnimationFrame.bind(window);
  let t0 = -1;
  let before = snap();
  win.__bisectRun = new Promise<Run>((resolve) => {
    const tick = (now: number) => {
      if (t0 < 0) t0 = now;
      const start = performance.now();
      // Counters since the last frame's callback belong to the last frame.
      const at = snap();
      const prev = frames[frames.length - 1];
      if (prev && at && before) {
        prev.ro = at.ro - before.ro;
        prev.roN = at.roN - before.roN;
        prev.roEntries = at.roEntries - before.roEntries;
        prev.rz = at.rz - before.rz;
        prev.rzN = at.rzN - before.rzN;
        prev.raf = at.raf - before.raf;
        prev.timer = at.timer - before.timer;
        prev.forced = at.forced - before.forced;
        prev.forcedN = at.forcedN - before.forcedN;
      }
      before = at;
      const rec: Frame = {
        t: now - t0,
        w: window.innerWidth,
        work: 0,
        raf: 0,
        ro: 0,
        roN: 0,
        roEntries: 0,
        rz: 0,
        rzN: 0,
        timer: 0,
        forced: 0,
        forcedN: 0,
      };
      frames.push(rec);
      const done = now - t0 >= total;
      pending.push(() => {
        rec.work = performance.now() - start;
        if (!done) return;
        if (observer) {
          loafRaw.push(...observer.takeRecords());
          observer.disconnect();
        }
        channel.port1.close();
        resolve({
          frames,
          entryTypes: types,
          loaf: loafRaw.map((raw) => {
            const e = raw as PerformanceEntry & { renderStart?: number; styleAndLayoutStart?: number };
            const end = e.startTime + e.duration;
            return {
              duration: e.duration,
              render: e.renderStart ? end - e.renderStart : 0,
              layout: e.styleAndLayoutStart ? end - e.styleAndLayoutStart : 0,
            };
          }),
        });
      });
      channel.port2.postMessage(0);
      if (!done) raf(tick);
    };
    raf(tick);
  });
}

/// Waits until the page's rows and scroll hold for 20 frames (or `maxMs`).
async function rest(maxMs: number): Promise<boolean> {
  const began = performance.now();
  const read = () => {
    const node = document.querySelector<HTMLElement>(".acpmux-scroll");
    if (!node) return `none|${document.body.scrollHeight}`;
    const rows = node.querySelectorAll(".acpmux-thread > .acpmux-row");
    return `${rows.length}|${node.scrollTop}|${node.scrollHeight}`;
  };
  let same = 0;
  let last = "";
  while (performance.now() - began < maxMs && same < 20) {
    await new Promise<number>((resolve) => requestAnimationFrame(resolve));
    const now = read();
    same = now === last ? same + 1 : 0;
    last = now;
  }
  return same >= 20;
}

/// Marks what two arms' styles select (sticky boxes; rounded boxes that clip), and counts them.
function tagSuspects(): {
  sticky: number;
  clip: number;
  backdrop: number;
  filter: number;
  mask: number;
  shadow: number;
  layers: number;
  elements: number;
  rows: number;
} {
  let sticky = 0;
  let clip = 0;
  let backdrop = 0;
  let filter = 0;
  let mask = 0;
  let shadow = 0;
  let layers = 0;
  const all = document.querySelectorAll<HTMLElement>("*");
  for (const el of all) {
    const cs = getComputedStyle(el) as CSSStyleDeclaration & Record<string, string>;
    if (cs.position === "sticky") {
      el.setAttribute("data-bisect-sticky", "");
      sticky += 1;
    }
    if (parseFloat(cs.borderTopLeftRadius) >= 8 && cs.overflow !== "visible") {
      el.setAttribute("data-bisect-clip", "");
      clip += 1;
    }
    const bf = cs.backdropFilter || cs.webkitBackdropFilter;
    if (bf && bf !== "none") backdrop += 1;
    if (cs.filter && cs.filter !== "none") filter += 1;
    const mi = cs.maskImage || cs.webkitMaskImage;
    if (mi && mi !== "none") mask += 1;
    if (cs.boxShadow && cs.boxShadow !== "none") shadow += 1;
    if ((cs.willChange && cs.willChange !== "auto") || cs.isolation === "isolate") layers += 1;
  }
  return {
    sticky,
    clip,
    backdrop,
    filter,
    mask,
    shadow,
    layers,
    elements: all.length,
    rows: document.querySelectorAll(".acpmux-row").length,
  };
}

/// Rewrites the page's stylesheets: viewport units to the px they are at this size, and/or every
/// width media query to its answer at this size. Returns how many declarations and rules changed.
function rewriteSheets(mode: "viewport-units" | "media-width" | "both"): {
  units: number;
  media: number;
  skipped: number;
} {
  const vw = window.innerWidth / 100;
  const vh = window.innerHeight / 100;
  const unit = /(-?\d*\.?\d+)(d|s|l)?(vw|vh|vmin|vmax|vi|vb)\b/g;
  const px = (_: string, n: string, _p: string, u: string) => {
    const per =
      u === "vw" || u === "vi"
        ? vw
        : u === "vh" || u === "vb"
          ? vh
          : u === "vmin"
            ? Math.min(vw, vh)
            : Math.max(vw, vh);
    return `${Number(n) * per}px`;
  };
  let units = 0;
  let media = 0;
  let skipped = 0;
  const walk = (rules: CSSRuleList) => {
    for (const rule of rules) {
      const styled = rule as CSSStyleRule;
      if (mode !== "media-width" && styled.style) {
        for (let i = 0; i < styled.style.length; i += 1) {
          const name = styled.style[i]!;
          const value = styled.style.getPropertyValue(name);
          unit.lastIndex = 0;
          if (!unit.test(value)) continue;
          unit.lastIndex = 0;
          styled.style.setProperty(name, value.replace(unit, px), styled.style.getPropertyPriority(name));
          units += 1;
        }
      }
      const cond = rule as CSSMediaRule;
      if (mode !== "viewport-units" && cond.media && /width|height|aspect|orientation/.test(cond.media.mediaText)) {
        const holds = window.matchMedia(cond.media.mediaText).matches;
        cond.media.mediaText = holds ? "all" : "not all";
        media += 1;
      }
      const group = rule as CSSGroupingRule;
      if (group.cssRules) walk(group.cssRules);
    }
  };
  for (const sheet of document.styleSheets) {
    try {
      walk(sheet.cssRules);
    } catch {
      skipped += 1;
    }
  }
  return { units, media, skipped };
}

/// The page's width media queries: each text, how many rules carry it and how many style rules sit
/// under them, and whether it holds now.
function listMedia(): { text: string; rules: number; styles: number; holds: boolean; first: string }[] {
  const found = new Map<string, { text: string; rules: number; styles: number; holds: boolean; first: string }>();
  const walk = (rules: CSSRuleList) => {
    for (const rule of rules) {
      const cond = rule as CSSMediaRule;
      if (cond.media && /width|height|aspect|orientation/.test(cond.media.mediaText)) {
        const text = cond.media.mediaText;
        const one = found.get(text) ?? { text, rules: 0, styles: 0, holds: window.matchMedia(text).matches, first: "" };
        one.rules += 1;
        one.styles += cond.cssRules.length;
        if (!one.first) one.first = ((cond.cssRules[0] as CSSStyleRule | undefined)?.selectorText ?? "").slice(0, 80);
        found.set(text, one);
      }
      const group = rule as CSSGroupingRule;
      if (group.cssRules) walk(group.cssRules);
    }
  };
  for (const sheet of document.styleSheets) {
    try {
      walk(sheet.cssRules);
    } catch {
      // A sheet the page may not read.
    }
  }
  return [...found.values()];
}

/// Freezes the width media queries (`which`: "*" or one media text) at their answer now; returns how
/// many rules changed. `undoMedia` puts them back.
function freezeMedia(which: string): number {
  const win = window as unknown as { __bisectMedia?: { list: MediaList; text: string }[] };
  const kept = (win.__bisectMedia ??= []);
  let changed = 0;
  const walk = (rules: CSSRuleList) => {
    for (const rule of rules) {
      const cond = rule as CSSMediaRule;
      if (
        cond.media &&
        /width|height|aspect|orientation/.test(cond.media.mediaText) &&
        (which === "*" || cond.media.mediaText === which)
      ) {
        const text = cond.media.mediaText;
        kept.push({ list: cond.media, text });
        cond.media.mediaText = window.matchMedia(text).matches ? "all" : "not all";
        changed += 1;
      }
      const group = rule as CSSGroupingRule;
      if (group.cssRules) walk(group.cssRules);
    }
  };
  for (const sheet of document.styleSheets) {
    try {
      walk(sheet.cssRules);
    } catch {
      // A sheet the page may not read.
    }
  }
  return changed;
}
function undoMedia(): void {
  const win = window as unknown as { __bisectMedia?: { list: MediaList; text: string }[] };
  for (const one of win.__bisectMedia ?? []) one.list.mediaText = one.text;
  win.__bisectMedia = [];
}

/// A forced style + layout for one 7 px width step of the root, 40 times: [style p50, style+layout p50].
function layoutStep(): { style: number; layout: number } {
  const root = document.getElementById("root") ?? document.body;
  const deep = document.querySelector<HTMLElement>(".acpmux-scroll") ?? root;
  const was = root.style.width;
  const st: number[] = [];
  const ly: number[] = [];
  for (let step = 0; step < 40; step += 1) {
    root.style.width = `${window.innerWidth - (step % 2 ? 7 : 14)}px`;
    const t0 = performance.now();
    void getComputedStyle(deep).color;
    const t1 = performance.now();
    void document.body.offsetHeight;
    st.push(t1 - t0);
    ly.push(performance.now() - t0);
  }
  root.style.width = was;
  void document.body.offsetHeight;
  const p50 = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)]!;
  return { style: p50(st), layout: p50(ly) };
}

// ---- the run ------------------------------------------------------------------------------------

const round1 = (value: number) => Math.round(value * 10) / 10;
const pct = (values: number[], p: number) => {
  if (values.length === 0) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(p * sorted.length) - 1))]!;
};

type ArmRun = {
  arm: string;
  pass: number;
  page: string;
  frames: number;
  p50: number;
  p95: number;
  max: number;
  over50: number;
  work_p50: number;
  work_p95: number;
  work_max: number;
  sizes_set: number;
  sizes_seen: number;
  seen_min: number;
  seen_end: number;
  sizes_ok: boolean;
  set_ms_p50: number;
  set_ms_p95: number;
  ro_per_frame: number;
  ro_entries_per_frame: number;
  ro_ms_p95: number;
  resize_events: number;
  matched: number;
  style_ms: number;
  layout_ms: number;
  note?: string;
  split?: Record<string, number>;
  gaps: number[];
  /// The frames over 25 ms: the width the frame began at, the width the next began at, the gap.
  long: [number, number, number][];
};

async function sweep(page: Page): Promise<{ run: Run; set: number[]; setMs: number[] }> {
  await page.setViewportSize({ width: WIDE, height: HEIGHT });
  await page.evaluate(rest, 20_000);
  await page.evaluate(startRecording, TOTAL_MS);
  const began = performance.now();
  const set: number[] = [];
  const setMs: number[] = [];
  let last = WIDE;
  for (;;) {
    const ms = performance.now() - began;
    if (ms >= TOTAL_MS) break;
    const width = widthAt(ms);
    if (width !== last) {
      const t0 = performance.now();
      await page.setViewportSize({ width, height: HEIGHT });
      setMs.push(performance.now() - t0);
      set.push(width);
      last = width;
    } else await Bun.sleep(4);
  }
  const run = await page.evaluate(() => (window as unknown as { __bisectRun: Promise<Run> }).__bisectRun);
  return { run, set, setMs };
}

function summarize(
  arm: string,
  pass: number,
  pageName: string,
  got: Awaited<ReturnType<typeof sweep>>,
  deep: boolean,
): ArmRun {
  const { run, set, setMs } = got;
  // The frames after the pre-roll (the bench's `all` phase).
  const frames = run.frames.filter((frame, index) => frame.t >= PREROLL_MS && index + 1 < run.frames.length);
  const gapOf = (frame: Frame) => run.frames[run.frames.indexOf(frame) + 1]!.t - frame.t;
  const gaps = frames.map(gapOf);
  const work = frames.map((frame) => frame.work);
  const seen = new Set(run.frames.map((frame) => frame.w));
  const seenMin = Math.min(...seen);
  const seenEnd = run.frames.at(-1)!.w;
  const out: ArmRun = {
    arm,
    pass,
    page: pageName,
    frames: gaps.length,
    p50: round1(pct(gaps, 0.5)),
    p95: round1(pct(gaps, 0.95)),
    max: round1(Math.max(0, ...gaps)),
    over50: gaps.filter((ms) => ms > 50).length,
    work_p50: round1(pct(work, 0.5)),
    work_p95: round1(pct(work, 0.95)),
    work_max: round1(Math.max(0, ...work)),
    sizes_set: new Set(set).size,
    sizes_seen: seen.size,
    seen_min: seenMin,
    seen_end: seenEnd,
    // The page went as narrow as the drag (within the jiggle's 10 px) and ended wide.
    sizes_ok: seenMin <= NARROW + 10 && seenEnd === WIDE && seen.size >= 10,
    set_ms_p50: round1(pct(setMs, 0.5)),
    set_ms_p95: round1(pct(setMs, 0.95)),
    ro_per_frame: round1(frames.reduce((sum, frame) => sum + frame.roN, 0) / Math.max(1, frames.length)),
    ro_entries_per_frame: round1(frames.reduce((sum, frame) => sum + frame.roEntries, 0) / Math.max(1, frames.length)),
    ro_ms_p95: round1(
      pct(
        frames.map((frame) => frame.ro),
        0.95,
      ),
    ),
    resize_events: frames.reduce((sum, frame) => sum + frame.rzN, 0),
    matched: -1,
    style_ms: 0,
    layout_ms: 0,
    gaps: gaps.map(round1),
    long: frames
      .filter((frame) => gapOf(frame) > 25)
      .map((frame) => [frame.w, run.frames[run.frames.indexOf(frame) + 1]!.w, round1(gapOf(frame))]),
  };
  if (deep) {
    // Over the long frames (> 50 ms), and over all: the mean of each part.
    const part = (pick: Frame[]) => {
      const mean = (of: (frame: Frame) => number) =>
        round1(pick.reduce((sum, frame) => sum + of(frame), 0) / Math.max(1, pick.length));
      return {
        n: pick.length,
        gap: mean(gapOf),
        work: mean((frame) => frame.work),
        raf: mean((frame) => frame.raf),
        ro: mean((frame) => frame.ro),
        resize: mean((frame) => frame.rz),
        timer: mean((frame) => frame.timer),
        forced: mean((frame) => frame.forced),
        forcedN: mean((frame) => frame.forcedN),
        roN: mean((frame) => frame.roN),
        idle: mean((frame) => Math.max(0, gapOf(frame) - frame.work)),
        // Inside work, not in a frame callback or an observer: style, layout and paint the engine ran.
        render: mean((frame) => Math.max(0, frame.work - frame.raf - frame.ro)),
      };
    };
    const long = part(frames.filter((frame) => gapOf(frame) > 50));
    const all = part(frames);
    out.split = Object.fromEntries([
      ...Object.entries(long).map(([key, value]) => [`long_${key}`, value]),
      ...Object.entries(all).map(([key, value]) => [`all_${key}`, value]),
      ["loaf_n", run.loaf.length],
      ["loaf_supported", run.entryTypes.includes("long-animation-frame") ? 1 : 0],
      ["loaf_render_mean", round1(run.loaf.reduce((sum, one) => sum + one.render, 0) / Math.max(1, run.loaf.length))],
      ["loaf_layout_mean", round1(run.loaf.reduce((sum, one) => sum + one.layout, 0) / Math.max(1, run.loaf.length))],
    ]);
  }
  return out;
}

const print = (one: ArmRun) =>
  console.log(
    `RESIZE_BISECT arm=${one.arm} pass=${one.pass} page=${one.page} frames=${one.frames} p50=${one.p50} p95=${one.p95} max=${one.max} over50=${one.over50} over25=${one.long.length} ` +
      `work_p50=${one.work_p50} work_p95=${one.work_p95} work_max=${one.work_max} layout_step_ms=${one.layout_ms} style_step_ms=${one.style_ms} ` +
      `ro/frame=${one.ro_per_frame} ro_entries/frame=${one.ro_entries_per_frame} resize_events=${one.resize_events} ` +
      `sizes=${one.sizes_ok ? "ok" : "BAD"} set=${one.sizes_set} seen=${one.sizes_seen} seen_min=${one.seen_min} seen_end=${one.seen_end} ` +
      `setViewportSize_ms p50=${one.set_ms_p50} p95=${one.set_ms_p95} n=${one.matched}${one.note ? ` note=${one.note}` : ""}` +
      (one.split ? ` split=${JSON.stringify(one.split)}` : ""),
  );

fs.mkdirSync(OUT, { recursive: true });
const arms = ARMS.filter((arm) => ONLY.length === 0 || arm.name === "control" || ONLY.includes(arm.name));
const served = await serveBenchPage("/bench/pane-resize-drag/index.html", { dev: false });
const build = buildLabel({ dev: false });
const engine = ENGINE === "chromium" ? chromium : webkit;
const browser = await engine.launch({ headless: true, timeout: 60_000 });
console.log(
  `resize-bisect build=${build} engine=${ENGINE} ${browser.version()} turns=${TURNS} passes=${PASSES} arms=${arms.length} drag=${WIDE}->${NARROW}->${WIDE}px over ${TOTAL_MS} ms`,
);
const results: ArmRun[] = [];
let reactChecked = false;

async function chatPage(deep: boolean): Promise<Page> {
  const page = await browser.newPage({ viewport: { width: WIDE, height: HEIGHT } });
  page.setDefaultTimeout(180_000);
  await page.addInitScript(installProbes, deep);
  await gotoBenchPage(page, served);
  if (!reactChecked) {
    await requireProductionReact(page, { dev: false });
    reactChecked = true;
  }
  await page.waitForFunction(() => "__seedLong" in window);
  await page.evaluate((count) => {
    (window as unknown as { __seedLong: (turns: number) => unknown }).__seedLong(count);
  }, TURNS);
  await page.evaluate(rest, 120_000);
  await sweep(page); // warm-up, not reported
  return page;
}

async function runArm(page: Page, arm: Arm, pass: number, pageName: string, deep = false): Promise<void> {
  let note: string | undefined;
  if (arm.sheets) {
    const changed = await page.evaluate(rewriteSheets, arm.sheets);
    note = `rewrote_units=${changed.units},media=${changed.media},sheets_skipped=${changed.skipped}`;
  }
  if (arm.media) note = `media_rules_frozen=${await page.evaluate(freezeMedia, arm.media)}`;
  const css =
    (arm.css ?? "") +
    (arm.inert ?? []).map((px) => `@media (max-width:${px}px){.bisect-no-such-element{color:red}}`).join("");
  const style = css ? await page.addStyleTag({ content: css }) : undefined;
  if (arm.sw)
    await page.evaluate(
      (sw) => ((window as unknown as { __bisect: Record<string, boolean> }).__bisect[sw] = true),
      arm.sw,
    );
  try {
    await page.evaluate(rest, 10_000);
    const matched = arm.probe ? await page.evaluate((sel) => document.querySelectorAll(sel).length, arm.probe) : -1;
    const got = await sweep(page);
    const one = summarize(arm.name, pass, pageName, got, deep);
    one.matched = matched;
    one.note = note;
    await page.evaluate(rest, 10_000);
    const step = await page.evaluate(layoutStep);
    one.style_ms = round1(step.style);
    one.layout_ms = round1(step.layout);
    results.push(one);
    print(one);
  } finally {
    if (arm.sw)
      await page.evaluate(
        (sw) => ((window as unknown as { __bisect: Record<string, boolean> }).__bisect[sw] = false),
        arm.sw,
      );
    if (style) await style.evaluate((node) => (node as Element).remove());
    if (arm.media) await page.evaluate(undoMedia);
    await page.evaluate(rest, 10_000);
  }
}

const failures: string[] = [];
try {
  for (let pass = 0; pass < PASSES; pass += 1) {
    // The empty page, in the same loop and with the same record.
    {
      const page = await browser.newPage({ viewport: { width: WIDE, height: HEIGHT } });
      try {
        await page.addInitScript(installProbes, false);
        await page.setContent("<!doctype html><body style='margin:0'><div style='height:100vh;background:#ccc'></div>");
        await sweep(page);
        const one = summarize("empty-page", pass, `empty${pass}`, await sweep(page), false);
        results.push(one);
        print(one);
      } finally {
        await page.close();
      }
    }
    // The reversible arms, interleaved on one page, a control every sixth arm and at the end.
    const page = await chatPage(false);
    try {
      if (pass === 0) console.log(`RESIZE_BISECT_PAGE ${JSON.stringify(await page.evaluate(tagSuspects))}`);
      else await page.evaluate(tagSuspects);
      const control = arms[0]!;
      // One arm per width media query the page has, that query alone frozen.
      const media = await page.evaluate(listMedia);
      if (pass === 0) for (const one of media) console.log(`RESIZE_BISECT_MEDIA ${JSON.stringify(one)}`);
      const perQuery: Arm[] =
        ONLY.length === 0 || ONLY.includes("per-media")
          ? media.map((one) => ({ name: `freeze[${one.text.replace(/\s+/g, "")}]`, media: one.text }))
          : [];
      const rest1 = [...arms.filter((arm) => arm.name !== "control" && !arm.sheets), ...perQuery];
      // Rotated per pass, so no arm always follows the same one.
      const order = rest1.map((_, index) => rest1[(index + pass * 7) % rest1.length]!);
      let since = 0;
      await runArm(page, control, pass, `chat${pass}`);
      for (const arm of order) {
        try {
          await runArm(page, arm, pass, `chat${pass}`);
        } catch (error) {
          failures.push(`${arm.name} pass ${pass}: ${String(error).split("\n")[0]}`);
          console.error(`resize-bisect: ${failures.at(-1)}`);
        }
        since += 1;
        if (since % 6 === 0) await runArm(page, control, pass, `chat${pass}`);
      }
      await runArm(page, control, pass, `chat${pass}`);
    } finally {
      await page.close();
    }
    // The stylesheet rewrites: a page each, that page's own control first.
    for (const arm of arms.filter((one) => one.sheets)) {
      const own = await chatPage(false);
      try {
        await runArm(own, { name: `control(${arm.name})` }, pass, `${arm.name}${pass}`);
        await runArm(own, arm, pass, `${arm.name}${pass}`);
        await runArm(own, { ...arm, sheets: undefined }, pass, `${arm.name}${pass}`);
      } catch (error) {
        failures.push(`${arm.name} pass ${pass}: ${String(error).split("\n")[0]}`);
        console.error(`resize-bisect: ${failures.at(-1)}`);
      } finally {
        await own.close();
      }
    }
  }
  // The split of a frame, on a page with the read and callback timers on (not in the arms' numbers).
  if (ONLY.length === 0 || ONLY.includes("probe")) {
    const page = await chatPage(true);
    try {
      for (let pass = 0; pass < 2; pass += 1) await runArm(page, { name: "probe" }, pass, "probe", true);
    } finally {
      await page.close();
    }
  }
} finally {
  await browser.close();
  await served.close();
}

// ---- the table ----------------------------------------------------------------------------------

const names = [...new Set(results.map((one) => one.arm))];
const median = (values: number[]) => pct(values, 0.5);
const table = names
  .map((name) => {
    const mine = results.filter((one) => one.arm === name);
    const p95s = mine.map((one) => one.p95);
    return {
      arm: name,
      runs: mine.length,
      frames: Math.round(mine.reduce((sum, one) => sum + one.frames, 0) / mine.length),
      p50: median(mine.map((one) => one.p50)),
      p95: median(p95s),
      p95_min: Math.min(...p95s),
      p95_max: Math.max(...p95s),
      max: Math.max(...mine.map((one) => one.max)),
      over50: round1(mine.reduce((sum, one) => sum + one.over50, 0) / mine.length),
      work_p95: median(mine.map((one) => one.work_p95)),
      layout_ms: median(mine.map((one) => one.layout_ms)),
      sizes_ok: mine.every((one) => one.sizes_ok),
      matched: mine[0]!.matched,
    };
  })
  .sort((a, b) => a.p95 - b.p95);
console.log("resize-bisect: ranked by p95 (median of runs; spread is min..max of the runs' p95)");
for (const row of table)
  console.log(
    `RESIZE_BISECT_RANK arm=${row.arm} runs=${row.runs} frames=${row.frames} p50=${row.p50} p95=${row.p95} p95_spread=${row.p95_min}..${row.p95_max} max=${row.max} over50=${row.over50} work_p95=${row.work_p95} layout_step_ms=${row.layout_ms} sizes=${row.sizes_ok ? "ok" : "BAD"} n=${row.matched}`,
  );
fs.writeFileSync(
  path.join(OUT, "resize-bisect.json"),
  JSON.stringify(
    { schema: "resize-bisect/v1", build, engine: ENGINE, turns: TURNS, passes: PASSES, failures, table, results },
    null,
    1,
  ),
);
console.log(
  `resize-bisect: wrote ${results.length} run(s) to ${OUT}${failures.length ? `; ${failures.length} failed` : ""}`,
);
if (results.length === 0 || failures.length > 0) process.exit(1);
