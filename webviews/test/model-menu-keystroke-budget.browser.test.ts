// cmux-web-test-timeout: 300
// Lawrence 2026-12-03, typing "opus" into the composer's model menu (a video: no letter showed
// until the word was typed, a Backspace took 300 ms to show): "i'm typing "o p u s" like opus but i
// think our search is super slow here, make it faster". The compact menu (QuickModelColumns) with
// the harnesses and router lists of his Mac (test/browser/visible-lists/model-menu.case.tsx, about
// 1,100 models), in a production build in headless Chromium. Each key of "opus" and its Backspaces:
// - leaves the field reading what was typed (no letter dropped or reordered), also typed in a burst;
// - mounts the rows in view (a viewport each side), not every match: "o" matches most of the catalog;
// - costs main-thread time (the key and its two frames) printed against 8 ms, one frame at 120 Hz,
//   with a ::warning over it, and another over CEILING_MS. Time never fails the file: perf never
//   blocks a merge (CLAUDE.md), and runners differ threefold (an owned runner under load took 53 ms
//   for "o" with this fix, a Blacksmith 8-vCPU one 15 ms). What fails is the old menu's class of cost
//   itself, counted the same on every runner: "o" mounting every match (977 rows) instead of the rows
//   in view (the second test).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { MODEL_LIST_ESTIMATES } from "../src/agent-session/acpmux/quickModelMenuModel";
import { requireBrowserLane } from "./support/requireBrowserLane";
import type { VisibleListsServer } from "./support/visibleLists";

/** One frame at 120 Hz: the goal, printed and warned. */
const KEY_BUDGET_MS = 8;
/** Printed with a ::warning: the old menu's keys, drawing every match, took this or more on a fast
 * runner (before the fix: p50 45 ms, p95 196 ms). */
const CEILING_MS = 50;
/** Rows (DrivenRow renders) one hover and one key may render: what they change, not the whole menu.
 * Measured (cmux#74194, a Linux VM): a hover renders none (the highlight is the list's attribute); a key
 * at most 25 (the drawn window's rows whose model or place changed, and the settings column's), 38 when
 * every drawn row was drawn again on each key. */
const HOVER_ROWS_MAX = 10;
const KEY_ROWS_MAX = 30;
/** JS heap the open menu may hold for each router model the catalog adds (x10 over x1), the catalog's own
 * models counted. cmux#74194: each search key's letters-only name was a chain of strings (one link a
 * piece), the same lowercase name and letters were held twice (search and rank), an id and name were
 * joined into a cache key, each name kept its own version and word-length arrays, and the full picker's
 * index was made for the compact menu too: 1,035 bytes a model (Blacksmith runner), 735 after. */
const MODEL_BYTES_MAX = 800;

await requireBrowserLane("model-menu-keystroke-budget.browser.test.ts", async () => {
  setDefaultTimeout(280_000);
  const { startVisibleLists } = await import("./support/visibleLists");
  let server: VisibleListsServer | undefined;
  beforeAll(async () => {
    server = await startVisibleLists();
  });
  afterAll(async () => {
    await server?.stop();
  });

  test("each key typed into the model menu's search keeps its letter, and its time is printed against one 120 Hz frame", async () => {
    for (const copies of [1, 10]) {
      const open = await server!.open("model-menu", copies);
      try {
        const keys = await open.measureKeys(32);
        console.log(
          `model-menu catalog x${copies}: key ms p50 ${keys.p50} p95 ${keys.p95} max ${keys.max} (each: ${keys.ms.join(" ")})`,
        );
        console.log(
          `model-menu catalog x${copies}: script/style/layout ms of the first keys: ${keys.parts
            .slice(0, 8)
            .map((part) => `${part.script}/${part.style}/${part.layout}`)
            .join(" ")}`,
        );
        expect(keys.wrongText, "the field after each key").toEqual([]);
        if (keys.p95 > KEY_BUDGET_MS)
          console.log(
            `::warning title=model-menu keystroke budget::catalog x${copies}: p95 ${keys.p95} ms per key, over ${KEY_BUDGET_MS} ms (one 120 Hz frame)`,
          );
        if (copies === 1 && keys.max > CEILING_MS)
          console.log(
            `::warning title=model-menu keystroke ceiling::catalog x1: the slowest key took ${keys.max} ms, over ${CEILING_MS} ms`,
          );
      } finally {
        await open.close();
      }
    }
  });

  test('"o", which most of the catalog matches, mounts the rows in view, not every match', async () => {
    const open = await server!.open("model-menu", 1);
    try {
      await open.page.focus(".acpmux-cols input");
      await open.page.keyboard.press("o");
      await open.page.evaluate(
        () => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))),
      );
      const { rows } = await open.counts();
      const viewRows = await open.page.evaluate(() => {
        const list = (
          window as unknown as { __visibleListControls: { list(): HTMLElement } }
        ).__visibleListControls.list();
        const row = list.querySelector<HTMLElement>('[role="option"]')!.getBoundingClientRect().height || 28;
        return Math.ceil(list.clientHeight / row);
      });
      console.log(`model-menu "o": ${rows} rows mounted, ${viewRows} in view`);
      // Drawn heights against the list's estimates (QuickModelColumns HEADING_ESTIMATE, ROW_ESTIMATE): an
      // entry off its estimate is measured and the list drawn again.
      const heights = await open.page.evaluate(() =>
        [...document.querySelectorAll('.acpmux-cols-list[role="listbox"] > *')].map(
          (element) =>
            `${element.getAttribute("role") ?? element.className.split(" ")[0]}:${element.getBoundingClientRect().height}`,
        ),
      );
      console.log(`model-menu "o": drawn heights ${[...new Set(heights)].join(" ")}`);
      // The view and half a view more below it (ListWindow OVERSCAN; at the list's top, none above): 11 for
      // 8 in view, where a whole view more each side mounted 15.
      expect(rows, `mounted rows against ${viewRows} in view`).toBeLessThanOrEqual(Math.ceil(1.5 * viewRows) + 1);
    } finally {
      await open.close();
    }
  });

  // Each key and each hover renders the rows it changes, not the whole menu: the menu's component
  // compiles (React Compiler), so a row whose props stay the same (the rail's tabs, the settings column,
  // a hover's other rows) is not rendered again. Counted from React's commits (DrivenRow renders), the
  // same on every runner. Before the menu compiled, every key and every hover rendered every row.
  test("a key or a hover renders only the rows it changes", async () => {
    const open = await server!.open("model-menu", 1);
    try {
      const typed = await open.measure("type", 8);
      const hovered = await open.measure("hover", 8);
      console.log(
        `model-menu row renders: per key max ${typed.rowRendersMax} mean ${typed.rowRendersMean.toFixed(1)}; ` +
          `per hover max ${hovered.rowRendersMax} mean ${hovered.rowRendersMean.toFixed(1)}`,
      );
      // A hover changes two rows' highlight (the one it leaves, the one it enters); the settings
      // column follows the highlighted row (its levels, providers and Fast, about eight rows).
      expect(hovered.rowRendersMax, "rows a hover renders").toBeLessThanOrEqual(HOVER_ROWS_MAX);
      // A key lists other matches in the drawn rows (about 15) and may move the settings column.
      expect(typed.rowRendersMax, "rows a key renders").toBeLessThanOrEqual(KEY_ROWS_MAX);
    } finally {
      await open.close();
    }
  });

  test("the open menu holds a bounded JS heap for each model a router adds", async () => {
    const heap = async (copies: number) => {
      const open = await server!.open("model-menu", copies);
      try {
        const cdp = await open.page.context().newCDPSession(open.page);
        await cdp.send("HeapProfiler.enable");
        await cdp.send("HeapProfiler.collectGarbage");
        const { usedSize } = (await cdp.send("Runtime.getHeapUsage")) as { usedSize: number };
        return usedSize;
      } finally {
        await open.close();
      }
    };
    const routers = (await import("./fixtures/lawrence-router-models.json")).default;
    // model-menu.case.tsx lists OpenCode's and Pi's lists, and oh-my-pi lists Pi's: nine more copies each.
    const added = 9 * (routers.opencode.length + 2 * routers.pi.length);
    const one = await heap(1);
    const ten = await heap(10);
    const perModel = Math.round((ten - one) / added);
    console.log(
      `model-menu heap: x1 ${(one / 1e6).toFixed(2)} MB, x10 ${(ten / 1e6).toFixed(2)} MB, ${perModel} bytes for each of ${added} models added`,
    );
    expect(perModel, "JS heap bytes per router model").toBeLessThanOrEqual(MODEL_BYTES_MAX);
  });

  // A heading not drawn yet is counted at its kind's estimate (quickModelMenuModel MODEL_LIST_ESTIMATES), and
  // one drawn at another height is measured and the list drawn again. Every
  // heading was counted as the first one measured, 23 px: the list's first child, padded less. Each later
  // heading, 27 px, drew the list again on the key that showed it, "p" after "o" among them (cmux#74194).
  test("the headings of a search are drawn at the heights they were counted at", async () => {
    const open = await server!.open("model-menu", 1);
    try {
      await open.page.focus(".acpmux-cols input");
      for (const key of ["o", "p"]) {
        await open.page.keyboard.press(key);
        await open.page.evaluate(
          () => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))),
        );
      }
      const headings = await open.page.evaluate(() =>
        [...document.querySelectorAll('.acpmux-cols-list[role="listbox"] > .acpmux-cols-group')].map((element) => ({
          first: element.previousElementSibling === null,
          height: element.getBoundingClientRect().height,
        })),
      );
      console.log(
        `model-menu "op": headings ${headings.map(({ first, height }) => `${first ? "first " : ""}${height}`).join(", ")}`,
      );
      expect(headings.length, "headings drawn").toBeGreaterThan(1);
      for (const { first, height } of headings)
        expect(
          Math.abs(height - (first ? MODEL_LIST_ESTIMATES.firstHeading : MODEL_LIST_ESTIMATES.heading)),
          `a ${first ? "first" : "later"} heading's height off its estimate`,
        ).toBeLessThan(1);
    } finally {
      await open.close();
    }
  });

  // The page's first full collection fell on a key of a search over a catalog ten times Lawrence's
  // (cmux#74194): opening the menu left 19 to 23 MB in V8's old generation (each tab's lists, groups and
  // search keys made for 11,000 models, and their garbage that outlived the young generation's
  // collections), past where V8 starts a full collection (less than its young generation's 16 MiB left
  // under the old generation's first 32 MiB limit), which it holds until the page has loaded: about
  // 0.6 s after the menu opened, 6 ms of the 14th key. Read from V8's own trace, with the heap left
  // after each young collection printed (the old generation and what survived).
  test("the open menu ten times over starts no full collection while 32 keys are typed", async () => {
    const open = await server!.open("model-menu", 10);
    try {
      const cdp = await open.page.context().newCDPSession(open.page);
      type Event = { name: string; ts: number; args?: { value?: Record<string, unknown>; usedHeapSizeAfter?: number } };
      const events: Event[] = [];
      cdp.on("Tracing.dataCollected", (data: { value: object[] }) => events.push(...(data.value as Event[])));
      await cdp.send("Tracing.start", {
        categories: "disabled-by-default-v8.gc,v8,devtools.timeline",
        transferMode: "ReportEvents",
      });
      await open.measureKeys(32);
      const done = new Promise<void>((resolve) => cdp.once("Tracing.tracingComplete", () => resolve()));
      await cdp.send("Tracing.end");
      await done;
      const full = events.filter((event) => event.name === "V8.GCIncrementalMarkingStart" || event.name === "MajorGC");
      const young = events
        .filter((event) => event.name === "MinorGC")
        .map((event) => event.args?.usedHeapSizeAfter ?? 0);
      console.log(
        `model-menu x10 over 32 keys: ${full.length} full collections ${JSON.stringify(full.map((event) => event.args?.value ?? event.args))}, ` +
          `heap after each young one ${young.map((bytes) => (bytes / 1e6).toFixed(1)).join(", ")} MB`,
      );
      expect(full.length, "full collections started while 32 keys were typed").toBe(0);
    } finally {
      await open.close();
    }
  });

  // Printed, not asserted: where a key spends its time (self time by function, from a CPU profile,
  // with the line it runs), so a slow run names its cause. "o" alone (the first search, most of the
  // catalog), "p" (the second, still most of it), then the rest of "opus" and back.
  test("prints where the keys of opus spend their time", async () => {
    const open = await server!.open("model-menu", 1);
    try {
      const cdp = await open.page.context().newCDPSession(open.page);
      await open.page.focus(".acpmux-cols input");
      await cdp.send("Debugger.enable");
      await cdp.send("Profiler.enable");
      await cdp.send("Profiler.setSamplingInterval", { interval: 100 });
      const sources = new Map<string, string[]>();
      const lineOf = async (scriptId: string, line: number) => {
        if (!sources.has(scriptId)) {
          const { scriptSource } = await cdp.send("Debugger.getScriptSource", { scriptId }).catch(() => ({
            scriptSource: "",
          }));
          sources.set(scriptId, scriptSource.split("\n"));
        }
        return (sources.get(scriptId)![line] ?? "").trim().slice(0, 110);
      };
      for (const keys of [["o"], ["p"], ["u", "s", "Backspace", "Backspace", "Backspace", "Backspace"]]) {
        await cdp.send("Profiler.start");
        for (const key of keys) {
          await open.page.keyboard.press(key);
          await open.page.evaluate(
            () => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))),
          );
        }
        const { profile } = await cdp.send("Profiler.stop");
        const self = new Map<string, { ms: number; scriptId: string; line: number }>();
        const byId = new Map(profile.nodes.map((node) => [node.id, node]));
        const gaps = profile.timeDeltas ?? [];
        (profile.samples ?? []).forEach((id, at) => {
          const { functionName, url, lineNumber, scriptId } = byId.get(id)!.callFrame;
          if (functionName === "(idle)" || functionName === "(program)") return;
          const name = `${functionName || "(anonymous)"} ${url.split("/").at(-1)}:${lineNumber + 1}`;
          const entry = self.get(name) ?? { ms: 0, scriptId, line: lineNumber };
          entry.ms += (gaps[at] ?? 0) / 1000;
          self.set(name, entry);
        });
        // Total time by function too (itself and what it calls), counted once per sample.
        const parent = new Map<number, number>();
        for (const node of profile.nodes) for (const child of node.children ?? []) parent.set(child, node.id);
        const total = new Map<string, number>();
        (profile.samples ?? []).forEach((id, at) => {
          const seen = new Set<string>();
          for (let node: number | undefined = id; node !== undefined; node = parent.get(node)) {
            const { functionName, url, lineNumber } = byId.get(node)!.callFrame;
            if (!functionName || functionName.startsWith("(")) continue;
            seen.add(`${functionName} ${url.split("/").at(-1)}:${lineNumber + 1}`);
          }
          for (const name of seen) total.set(name, (total.get(name) ?? 0) + (gaps[at] ?? 0) / 1000);
        });
        console.log(
          `model-menu ${keys.join(" ")}, total ms:\n${[...total]
            .sort((a, b) => b[1] - a[1])
            .slice(0, 60)
            .map(([name, ms]) => `  ${ms.toFixed(1)}  ${name}`)
            .join("\n")}`,
        );
        const top = [...self].sort((a, b) => b[1].ms - a[1].ms).slice(0, 20);
        const lines = await Promise.all(top.map(([, entry]) => lineOf(entry.scriptId, entry.line)));
        console.log(
          `model-menu ${keys.join(" ")}, self ms:\n${top
            .map(([name, entry], index) => `  ${entry.ms.toFixed(1)}  ${name}  | ${lines[index]}`)
            .join("\n")}`,
        );
      }
    } finally {
      await open.close();
    }
  });

  // Printed, not asserted: each style recalculation and layout a key of "opus" runs (a trace), with
  // how many elements it styled or laid out and the script that forced it, if one did: a key that
  // restyles the whole menu, or lays it out twice, names its cause.
  test("prints the style and layout work of each key of opus", async () => {
    const open = await server!.open("model-menu", 1);
    try {
      const cdp = await open.page.context().newCDPSession(open.page);
      await open.page.focus(".acpmux-cols input");
      for (const key of ["o", "p", "u", "s", "Backspace"]) {
        const events: { name: string; dur?: number; args?: Record<string, unknown> }[] = [];
        const collect = (data: { value: object[] }) => events.push(...(data.value as typeof events));
        cdp.on("Tracing.dataCollected", collect);
        const done = new Promise<void>((resolve) => cdp.once("Tracing.tracingComplete", () => resolve()));
        await cdp.send("Tracing.start", {
          categories:
            "devtools.timeline,disabled-by-default-devtools.timeline,disabled-by-default-devtools.timeline.stack,disabled-by-default-devtools.timeline.invalidationTracking,disabled-by-default-blink.debug",
          transferMode: "ReportEvents",
        });
        await open.page.keyboard.press(key);
        await open.page.evaluate(
          () => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))),
        );
        await cdp.send("Tracing.end");
        await done;
        cdp.off("Tracing.dataCollected", collect);
        const lines = events
          .filter((event) => (event.name === "UpdateLayoutTree" || event.name === "Layout") && event.dur)
          .map((event) => {
            const begin = (event.args?.beginData ?? {}) as {
              dirtyObjects?: number;
              totalObjects?: number;
              stackTrace?: { functionName: string; lineNumber: number }[];
            };
            const count =
              event.name === "Layout"
                ? `${begin.dirtyObjects ?? "?"}/${begin.totalObjects ?? "?"} objects`
                : `${(event.args?.elementCount as number | undefined) ?? "?"} elements`;
            const forced = begin.stackTrace?.[0];
            return `${event.name} ${((event.dur ?? 0) / 1000).toFixed(2)} ms ${count}${forced ? ` forced by ${forced.functionName || "(anonymous)"}:${forced.lineNumber + 1}` : ""}`;
          });
        console.log(`model-menu key ${key}: ${lines.length} style/layout passes\n  ${lines.join("\n  ")}`);
        // Why elements were restyled: each invalidation's reason and node, counted.
        const reasons = new Map<string, number>();
        for (const event of events) {
          if (!event.name.endsWith("InvalidationTracking")) continue;
          const data = (event.args?.data ?? {}) as {
            reason?: string;
            nodeName?: string;
            invalidationList?: { classes?: string[]; attribute?: string; id?: string }[];
            stackTrace?: { functionName: string }[];
          };
          const what = data.invalidationList
            ?.map((each) => each.classes?.join(".") ?? each.attribute ?? each.id)
            .join(",");
          const label = `${event.name} ${data.reason ?? ""} ${(data.nodeName ?? "").slice(0, 60)}${what ? ` [${what}]` : ""}${data.stackTrace?.[0] ? ` by ${data.stackTrace[0].functionName || "(anonymous)"}` : ""}`;
          reasons.set(label, (reasons.get(label) ?? 0) + 1);
        }
        if (reasons.size)
          console.log(
            `model-menu key ${key}: invalidations (count)\n  ${[...reasons]
              .sort((a, b) => b[1] - a[1])
              .slice(0, 25)
              .map(([label, count]) => `${count} ${label}`)
              .join("\n  ")}`,
          );
        // The selectors the key's style passes spent their time on (Chrome's selector stats).
        type SelectorStat = { selector: string; "elapsed (us)": number; match_attempts: number; match_count: number };
        const selectors = new Map<string, SelectorStat>();
        for (const event of events)
          for (const stat of ((event.args?.selector_stats as { selector_timings?: SelectorStat[] } | undefined)
            ?.selector_timings ?? []) as SelectorStat[]) {
            const known = selectors.get(stat.selector) ?? {
              ...stat,
              "elapsed (us)": 0,
              match_attempts: 0,
              match_count: 0,
            };
            known["elapsed (us)"] += stat["elapsed (us)"] || 0;
            known.match_attempts += stat.match_attempts;
            known.match_count += stat.match_count;
            selectors.set(stat.selector, known);
          }
        const costly = [...selectors.values()].sort((a, b) => b["elapsed (us)"] - a["elapsed (us)"]).slice(0, 12);
        if (costly.length)
          console.log(
            `model-menu key ${key}: costliest selectors (us, attempts, matches)\n  ${costly
              .map(
                (stat) =>
                  `${stat["elapsed (us)"].toFixed(0)} ${stat.match_attempts} ${stat.match_count}  ${stat.selector.slice(0, 140)}`,
              )
              .join("\n  ")}`,
          );
      }
    } finally {
      await open.close();
    }
  });

  test('"opus" typed in a burst reads "opus" and lists Opus first', async () => {
    const open = await server!.open("model-menu", 1);
    try {
      await open.page.focus(".acpmux-cols input");
      await open.page.keyboard.type("opus");
      await open.page.evaluate(
        () => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))),
      );
      const shown = await open.page.evaluate(() => ({
        text: document.querySelector<HTMLInputElement>(".acpmux-cols input")!.value,
        first: document.querySelector('.acpmux-cols-list[role="listbox"] [role="option"] .acpmux-cols-name')
          ?.textContent,
      }));
      expect(shown.text).toBe("opus");
      expect(shown.first).toBe("Opus 5.5");
    } finally {
      await open.close();
    }
  });
});
