// cmux-web-test-timeout: 900
// l10n-allow-file: typed search queries, not shipped UI.
// A keystroke in a page's search field costs at most one 120 Hz frame of main-thread work, from the
// key down to its results on screen (Lawrence, 2026-12-02: "search in settings feels laggy"). Every
// page with a search field the person types into: Settings, Keyboard Shortcuts, History, Passwords
// and Bookmarks.
//
// The pages as they ship: scripts/pages/bundle.mjs (the app's page bundler: production React, React
// Compiler on, each page's CSS), strings as the app loads them, each page's in-memory mock (`?mock`).
// Real keys, typed one at a time with the page idle between them. Per key:
//   busy_ms     main-thread work the key caused (script, style, layout, paint), from the key down to
//               its results drawn with every motion they started at rest. WebKit (the engine the app
//               draws its pages with): the sum of the delays a chain of zero-delay messages saw, each
//               delay a task or a frame that ran first. Chromium: the engine's own task time
//               (Performance.getMetrics TaskDuration), since a message chain there holds off its
//               frames and the page never rests;
//   block_ms    WebKit: the longest of those delays (a frame the key held up);
//   results_ms  the key down to the end of the first frame that shows its last change (this one
//               includes the wait for the display's next frame).
// The budget is busy_ms p95, per page and engine (BUDGET_MS: one frame at 120 Hz).
//
// Not on a Mac (CLAUDE.md): CMUX_BROWSER_TESTS=1 bun test test/search-field-keystroke-browser.test.ts
// SEARCH_KEYSTROKE_PAGES=settings,history and SEARCH_KEYSTROKE_ENGINES=webkit pick; SEARCH_KEYSTROKE_QUERIES
// (comma-separated) types other searches; SEARCH_KEYSTROKE_OUT=file.jsonl keeps every sample;
// SEARCH_KEYSTROKE_PROFILE=1 prints Chromium's CPU profile over the typing, by function.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium, webkit, type BrowserType, type Page } from "playwright";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

/** One 120 Hz frame. */
const BUDGET_MS = Number(process.env.SEARCH_KEYSTROKE_BUDGET_MS ?? 8);

type Surface = {
  page: string;
  /** After `index.html?mock`. */
  hash?: string;
  field: string;
  /** Real searches: what a person types there, one key at a time. */
  queries: string[];
  /** The page loads its strings before its module (build-pages-web.sh SPLIT_STRINGS). */
  splitStrings?: boolean;
};

const SURFACES: Surface[] = [
  {
    page: "settings",
    hash: "#/settings/general",
    field: "[data-settings-search]",
    queries: ["font", "theme", "cursor blink", "notification", "shortcut", "scroll"],
    splitStrings: true,
  },
  { page: "keybindings", field: ".keys-search", queries: ["split", "close tab", "palette", "workspace"] },
  { page: "history", field: ".history-search", queries: ["github", "docs", "cmux"] },
  { page: "passwords", field: ".pw-search", queries: ["git", "mail", "example"] },
  { page: "bookmarks", field: ".bm-search", queries: ["news", "git", "docs"] },
].filter(
  (surface) =>
    !process.env.SEARCH_KEYSTROKE_PAGES || process.env.SEARCH_KEYSTROKE_PAGES.split(",").includes(surface.page),
);

type KeySample = {
  key: string;
  query: string;
  busy_ms: number;
  block_ms: number;
  results_ms: number;
  /** The page never came to rest after the key (20 s). */
  stuck?: true;
};

type CpuProfile = {
  nodes: { id: number; callFrame: { functionName: string; url: string; lineNumber: number; columnNumber: number }; children?: number[] }[];
  samples: number[];
  timeDeltas: number[];
};

/** The profile's heaviest functions, by self time and by total time (a function's own frames and every
 * frame under it, counted once per sample). */
function printProfile(page: string, profile: CpuProfile) {
  const byId = new Map(profile.nodes.map((node) => [node.id, node]));
  const parent = new Map<number, number>();
  for (const node of profile.nodes) for (const child of node.children ?? []) parent.set(child, node.id);
  const name = (id: number) => {
    const frame = byId.get(id)!.callFrame;
    return `${frame.functionName || "(anonymous)"} ${frame.url.split("/").pop()}:${frame.lineNumber + 1}:${frame.columnNumber + 1}`;
  };
  const self = new Map<string, number>();
  const total = new Map<string, number>();
  profile.samples.forEach((id, index) => {
    const ms = (profile.timeDeltas[index + 1] ?? 0) / 1000;
    self.set(name(id), (self.get(name(id)) ?? 0) + ms);
    const seen = new Set<string>();
    for (let at: number | undefined = id; at !== undefined; at = parent.get(at)) {
      const key = name(at);
      if (seen.has(key)) continue;
      seen.add(key);
      total.set(key, (total.get(key) ?? 0) + ms);
    }
  });
  const top = (map: Map<string, number>, count: number) =>
    [...map].sort((a, b) => b[1] - a[1]).slice(0, count).map(([key, ms]) => `${ms.toFixed(1).padStart(8)} ${key}`);
  console.log(`profile ${page} self:\n${top(self, 90).join("\n")}`);
  console.log(`profile ${page} total:\n${top(total, 160).join("\n")}`);
}

/** The in-page probe: armed before each key, it answers once the key's work has settled. With
 * `ping`, a chain of zero-delay messages measures the work (WebKit); without, only the settle. */
function installProbe(ping: boolean) {
  type Pending = {
    t0: number;
    lastMutation: number;
    lastBusy: number;
    busy: number;
    block: number;
    frameEnds: number[];
  };
  // The clock's step: WebKit gives pages a coarse performance.now() (1 ms unless cross-origin
  // isolated), and a message that crosses a step reads as one step late though it waited for nothing.
  let quantum = Number.POSITIVE_INFINITY;
  for (let i = 0, last = performance.now(); ping && i < 200_000 && quantum > 0.001; i += 1) {
    const now = performance.now();
    if (now > last) quantum = Math.min(quantum, now - last);
    last = now;
  }
  const w = window as unknown as { __keyProbe: { arm(): Promise<object>; quantum(): number } };
  let pending: Pending | null = null;
  let settle: ((sample: object) => void) | null = null;
  let quiet = 0;
  // Mutations the key caused: the field's own text and the results it draws.
  new MutationObserver(() => {
    if (pending) pending.lastMutation = performance.now();
  }).observe(document.body, { subtree: true, childList: true, attributes: true, characterData: true });
  const channel = new MessageChannel();
  let sentAt = 0;
  const send = () => {
    sentAt = performance.now();
    channel.port2.postMessage(0);
  };
  channel.port1.onmessage = () => {
    const now = performance.now();
    // A zero-delay message waits only for the work queued before it: a task, or a frame's style,
    // layout and paint. Under a quarter millisecond (or one clock step) is the message's own cost.
    const delay = now - sentAt - (quantum > 0.25 ? quantum : 0);
    if (pending && delay > 0.25) {
      pending.busy += delay;
      pending.block = Math.max(pending.block, delay);
      // Idle means no task longer than a millisecond: a loaded engine's own message hop can pass a
      // quarter millisecond now and then.
      if (delay > 1) pending.lastBusy = now;
    }
    if (pending) send();
  };
  const frame = () => {
    const p = pending;
    if (!p) return;
    // A frame's end: the first message after its rAF callbacks (style, layout and paint run before it).
    const after = new MessageChannel();
    after.port1.onmessage = () => p.frameEnds.push(performance.now());
    after.port2.postMessage(0);
    const moving = document.getAnimations().some((animation) => animation.playState === "running");
    const drawn = p.frameEnds.some((end) => end > p.lastMutation);
    const now = performance.now();
    // Settled: drawn, nothing moving, and neither the DOM nor the main thread busy for 50 ms (a
    // render React splits into slices changes no DOM until it commits).
    quiet = !moving && drawn && now - p.lastMutation > 50 && (!ping || now - p.lastBusy > 50) ? quiet + 1 : 0;
    // Never at rest in 20 s (a motion that never ends, a page that keeps changing): answer, marked.
    const stuck = now - p.t0 > 20_000;
    if (quiet >= 3 || stuck) {
      pending = null;
      settle?.({
        busy_ms: p.busy,
        block_ms: p.block,
        results_ms: (p.frameEnds.find((end) => end > p.lastMutation) ?? p.lastMutation) - p.t0,
        ...(stuck ? { stuck: true } : {}),
      });
      return;
    }
    requestAnimationFrame(frame);
  };
  const start = (event: Event) => {
    if (pending || !settle) return;
    pending = { t0: event.timeStamp, lastMutation: 0, lastBusy: 0, busy: 0, block: 0, frameEnds: [] };
    quiet = 0;
    // The first message waits for the rest of the key's own task (input event, React's sync render).
    if (ping) send();
    requestAnimationFrame(frame);
  };
  document.addEventListener("keydown", start, true);
  w.__keyProbe = {
    quantum: () => quantum,
    arm: () =>
      new Promise((done) => {
        settle = (sample) => {
          settle = null;
          done(sample);
        };
      }),
  };
}

await requireBrowserLane("search-field-keystroke-browser.test.ts", async () => {
  setDefaultTimeout(900_000);
  const engines: [string, BrowserType][] = [];
  for (const [name, engine] of [
    ["webkit", webkit],
    ["chromium", chromium],
  ] as const)
    if (process.env.SEARCH_KEYSTROKE_ENGINES && !process.env.SEARCH_KEYSTROKE_ENGINES.split(",").includes(name)) continue;
    else if (await probeEngineOrSkip(`search-field-keystroke-${name}`, name, engine)) engines.push([name, engine]);
  const webviews = path.resolve(import.meta.dir, "..");
  const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "search-field-keystroke-"));
  let statics: ReturnType<typeof Bun.serve> | undefined;

  beforeAll(async () => {
    const bundled = Bun.spawnSync(["bun", "scripts/pages/bundle.mjs", out, ...SURFACES.map((s) => s.page)], {
      cwd: webviews,
      stdout: "inherit",
      stderr: "inherit",
    });
    if (bundled.exitCode !== 0) throw new Error(`bundle.mjs exited ${bundled.exitCode}`);
    for (const surface of SURFACES) {
      const dir = path.join(out, surface.page);
      const css = fs.existsSync(path.join(dir, "app.css")) ? fs.readFileSync(path.join(dir, "app.css"), "utf8") : "";
      let strings = "";
      if (surface.splitStrings) {
        // English, as the app loads it before the page's module.
        const table = JSON.parse(
          fs.readFileSync(path.join(webviews, `src/pages/${surface.page}/generated/strings.json`), "utf8"),
        ) as Record<string, Record<string, string>>;
        strings = `<script>window.__cmuxStrings = { en: ${JSON.stringify(table.en).replace(/<\/script/gi, "<\\/script")} };</script>`;
      }
      fs.writeFileSync(
        path.join(dir, "index.html"),
        [
          `<!doctype html><html lang="en" data-cmux-page="${surface.page}"><head><meta charset="utf-8" />`,
          strings,
          '<link rel="stylesheet" href="../__shared/page-base.css" />',
          `<style>${css}</style></head><body><main id="root"></main>`,
          '<script type="module">import "./app.js";</script></body></html>',
        ].join("\n"),
      );
    }
    statics = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        const pathname = decodeURIComponent(new URL(request.url).pathname);
        const file = Bun.file(path.join(out, pathname));
        // Cross-origin isolated, so the page's clock is fine-grained (WebKit coarsens it to 1 ms otherwise).
        const headers = { "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp" };
        return (await file.exists())
          ? new Response(file, { headers })
          : new Response("not found", { status: 404, headers });
      },
    });
  }, 600_000);

  afterAll(async () => {
    await statics?.stop(true);
    fs.rmSync(out, { recursive: true, force: true });
  });

  /** Chromium's task time so far, in ms (none in WebKit). */
  type TaskClock = () => Promise<number>;

  const typeAll = async (page: Page, surface: Surface, samples: KeySample[], taskMs: TaskClock | null) => {
    const field = page.locator(surface.field).first();
    const press = async (key: string, query: string, record: boolean) => {
      const settled = page.evaluate(() =>
        (window as unknown as { __keyProbe: { arm(): Promise<object> } }).__keyProbe.arm(),
      );
      const before = taskMs ? await taskMs() : 0;
      await page.keyboard.press(key === " " ? "Space" : key);
      const sample = (await Promise.race([
        settled,
        new Promise((_, fail) =>
          setTimeout(() => fail(new Error(`${JSON.stringify(query)} ${key}: no answer in 60 s`)), 60_000),
        ),
      ])) as Omit<KeySample, "key" | "query">;
      if (taskMs) sample.busy_ms = (await taskMs()) - before;
      if (record) samples.push({ key, query, ...sample });
      if (record && process.env.SSL_DOM_DIAG) {
        const dom = await page.evaluate(() => {
          const r = document.querySelector("[data-search-results]");
          if (!r) return null;
          const q = (sel: string) => r.querySelectorAll(sel).length;
          return {
            sections: q(".result-section"),
            catBoxes: q("[data-category-sketch]"),
            groups: q(".group"),
            groupBoxes: q(".group-sketch"),
            slots: q(".search-slot"),
            sketches: q(".search-slot[data-sketch]"),
            rows: q("[data-row-key]"),
            faces: q("[data-face]"),
            nodes: r.querySelectorAll("*").length,
            page: document.querySelectorAll("*").length,
            scroll: document.querySelector("main.content")?.scrollTop ?? null,
          };
        });
        console.log("DOMDIAG", JSON.stringify(query), JSON.stringify(sample.busy_ms), JSON.stringify(dom));
      }
    };
    const clear = async () => {
      await field.fill("");
      await page.evaluate(
        () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(null)))),
      );
    };
    await field.click();
    // One warm-up search: the first one loads the results' lazy parts.
    for (const key of "warm") await press(key, "warm", false);
    await clear();
    const queries = process.env.SEARCH_KEYSTROKE_QUERIES?.split(",") ?? surface.queries;
    for (const query of queries) {
      for (let i = 0; i < query.length; i += 1) await press(query[i]!, query.slice(0, i + 1), true);
      // Taking the query back is typing too.
      await press("Backspace", query.slice(0, -1), true);
      await clear();
    }
  };

  const measure = async (surface: Surface, name: string, engine: BrowserType) => {
    const browser = await engine.launch({ headless: true });
    try {
      const page = await browser.newPage({ viewport: { width: 1100, height: 820 } });
      await page.goto(`http://127.0.0.1:${statics!.port}/${surface.page}/index.html?mock${surface.hash ?? ""}`);
      await page.locator(surface.field).first().waitFor({ timeout: 60_000 });
      const cdp = name === "chromium" ? await page.context().newCDPSession(page) : null;
      await page.evaluate(installProbe, cdp === null);
      const metrics = async (): Promise<Record<string, number>> => {
        if (!cdp) return {};
        const { metrics: list } = (await cdp.send("Performance.getMetrics")) as {
          metrics: { name: string; value: number }[];
        };
        return Object.fromEntries(list.map((metric) => [metric.name, metric.value]));
      };
      if (cdp) await cdp.send("Performance.enable");
      const profiling = cdp !== null && process.env.SEARCH_KEYSTROKE_PROFILE === "1";
      if (profiling) {
        await cdp!.send("Profiler.enable");
        await cdp!.send("Profiler.setSamplingInterval", { interval: 100 });
        await cdp!.send("Profiler.start");
      }
      const start = await metrics();
      const samples: KeySample[] = [];
      await typeAll(page, surface, samples, cdp ? async () => ((await metrics()).TaskDuration ?? 0) * 1000 : null);
      const end = await metrics();
      if (profiling) printProfile(surface.page, ((await cdp!.send("Profiler.stop")) as { profile: CpuProfile }).profile);
      const quantum = await page.evaluate(() =>
        (window as unknown as { __keyProbe: { quantum(): number } }).__keyProbe.quantum(),
      );
      // Chromium's own totals per key (ms; counts per key), cleared queries included.
      const phases = cdp
        ? Object.fromEntries(
            ["ScriptDuration", "RecalcStyleDuration", "LayoutDuration", "TaskDuration", "RecalcStyleCount", "LayoutCount"].map(
              (metric) => [
                metric,
                Math.round(
                  (((end[metric] ?? 0) - (start[metric] ?? 0)) * (metric.endsWith("Count") ? 100 : 100_000)) /
                    samples.length,
                ) / 100,
              ],
            ),
          )
        : undefined;
      return { samples, phases, quantum };
    } finally {
      await browser.close();
    }
  };

  const percentile = (values: number[], p: number) => {
    const sorted = [...values].sort((a, b) => a - b);
    return sorted[Math.min(sorted.length - 1, Math.round(p * (sorted.length - 1)))] ?? 0;
  };
  const round = (value: number) => Math.round(value * 10) / 10;
  const summary = (samples: KeySample[], metric: "busy_ms" | "block_ms" | "results_ms") => {
    const values = samples.map((sample) => sample[metric]);
    return { p50: round(percentile(values, 0.5)), p95: round(percentile(values, 0.95)), max: round(Math.max(...values)) };
  };

  for (const surface of SURFACES) {
    for (const [name, engine] of engines) {
      test(`${surface.page} ${name}: a search keystroke costs at most ${BUDGET_MS} ms of main-thread work (p95)`, async () => {
        const measured = await measure(surface, name, engine);
        const { samples, phases, quantum } = measured;
        const report = {
          page: surface.page,
          engine: name,
          clock_ms: quantum,
          keys: samples.length,
          busy_ms: summary(samples, "busy_ms"),
          block_ms: summary(samples, "block_ms"),
          results_ms: summary(samples, "results_ms"),
          stuck: samples.filter((sample) => sample.stuck).length,
          phases,
          slowest: [...samples]
            .sort((a, b) => b.busy_ms - a.busy_ms)
            .slice(0, 4)
            .map((sample) => `${JSON.stringify(sample.query)} ${sample.key}: ${round(sample.busy_ms)}`),
        };
        console.log(`search-field-keystroke ${JSON.stringify(report)}`);
        if (process.env.SEARCH_KEYSTROKE_OUT)
          fs.appendFileSync(process.env.SEARCH_KEYSTROKE_OUT, `${JSON.stringify({ ...report, samples })}\n`);
        expect(report.stuck).toBe(0);
        expect(report.busy_ms.p95).toBeLessThanOrEqual(BUDGET_MS);
      });
    }
  }
});
