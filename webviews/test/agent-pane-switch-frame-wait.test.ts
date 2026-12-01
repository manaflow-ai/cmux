// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Chat switch back: the work between the page's own `visibilitychange` listeners and its first frame
// callback (the chat-snappy bench's chat_switch frameWait, 23-76 ms p95 on the fleet). Leo,
// 2026-11-25, paraphrased: cloud chat took 40+ s to a first token, with layout shifts, and local
// felt un-snappy too. The page hides as the app's hidden chat pages do (`visibilityState` "hidden",
// `visibilitychange`, frame callbacks held until it shows: callbacks asked while hidden run first, as
// the engine runs them). Shown again from a task, as the engine's own show task does, it records
// the listeners' end, every task and frame callback that runs before the first frame with rows,
// and a CPU profile of that window, then prints its top functions.
// Locally: CMUX_BROWSER_TESTS=1 bun test test/agent-pane-switch-frame-wait.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

type Switch = {
  queuedMs: number;
  showWorkMs: number;
  frameWaitMs: number;
  rowsAtShow: number;
  rowsAtFrame: number;
  callbacksBefore: number;
  tasksBefore: { kind: string; ms: number; at: number }[];
  loaf: unknown[];
};

await requireBrowserLane("agent-pane-switch-frame-wait.test.ts", async () => {
  setDefaultTimeout(600_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const { events, session } = papercutEvents({ turns: 40, running: false });
  const answer = (method: string): unknown => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        return { session, lastSeq: events.length, events, hasMore: false };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: events.length };
      default:
        return null;
    }
  };

  let browser: Browser | undefined;
  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string };
          if (message.id !== undefined)
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method) }));
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/", { timeoutMs: 600_000, jobs: 4 });
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Hidden as a covered chat page: frame callbacks wait, and those asked while hidden run before any
  /// asked by the show. `chatnftSwitch()` shows the page from a task and resolves with what ran
  /// before its first frame with rows.
  const installHide = (page: Page) =>
    page.addInitScript(() => {
      const ROW = ".acpmux-thread .acpmux-row[data-row-id]";
      let hidden = false;
      const raf = window.requestAnimationFrame.bind(window);
      const caf = window.cancelAnimationFrame.bind(window);
      const waiting = new Map<number, FrameRequestCallback>();
      let ids = 1 << 29;
      let callbacks = 0;
      window.requestAnimationFrame = (run) => {
        const counted: FrameRequestCallback = (time) => {
          callbacks++;
          run(time);
        };
        if (!hidden) return raf(counted);
        ids += 1;
        waiting.set(ids, counted);
        return ids;
      };
      window.cancelAnimationFrame = (id) => {
        if (!waiting.delete(id)) caf(id);
      };
      Object.defineProperty(document, "visibilityState", {
        configurable: true,
        get: () => (hidden ? "hidden" : "visible"),
      });
      Object.defineProperty(document, "hidden", { configurable: true, get: () => hidden });
      // Timer tasks between the show and the frame.
      const tasks: { kind: string; ms: number; at: number }[] = [];
      let watching = false;
      const timeout = window.setTimeout.bind(window);
      window.setTimeout = ((run: TimerHandler, ms?: number, ...rest: unknown[]) =>
        timeout(
          typeof run === "function"
            ? (...args: unknown[]) => {
                const at = performance.now();
                (run as (...a: unknown[]) => void)(...args);
                if (watching) tasks.push({ kind: `setTimeout(${ms ?? 0})`, ms: performance.now() - at, at });
              }
            : run,
          ms,
          ...rest,
        )) as typeof window.setTimeout;
      const w = window as unknown as Record<string, unknown>;
      w.chatnftHide = (next: boolean) => {
        hidden = next;
        document.dispatchEvent(new Event("visibilitychange"));
      };
      w.chatnftSwitch = () =>
        new Promise((resolve) => {
          const loaf: unknown[] = [];
          let observer: PerformanceObserver | undefined;
          try {
            observer = new PerformanceObserver((list) => {
              for (const entry of list.getEntries()) loaf.push(entry.toJSON());
            });
            observer.observe({ type: "long-animation-frame", buffered: false });
          } catch {}
          timeout(() => {
            const visible = performance.now();
            hidden = false;
            // The engine's order: callbacks asked while hidden first, then the show's own.
            const due = [...waiting.values()];
            waiting.clear();
            for (const run of due) raf(run);
            callbacks = 0;
            tasks.length = 0;
            watching = true;
            let shown = 0;
            let rowsAtShow = 0;
            raf(function tick() {
              const ran = performance.now();
              const rows = document.querySelectorAll(ROW).length;
              if (!rows) return raf(tick);
              const callbacksBefore = callbacks;
              watching = false;
              timeout(() => {
                observer?.disconnect();
                resolve({
                  queuedMs: 0,
                  showWorkMs: shown - visible,
                  frameWaitMs: ran - shown,
                  rowsAtShow,
                  rowsAtFrame: rows,
                  callbacksBefore,
                  tasksBefore: tasks.filter((t) => t.at < ran).map((t) => ({ ...t, at: t.at - shown })),
                  loaf,
                });
              }, 200);
            });
            document.dispatchEvent(new Event("visibilitychange"));
            // The listeners' microtasks (React's discrete flush) run before the task ends.
            queueMicrotask(() =>
              queueMicrotask(() => {
                shown = performance.now();
                rowsAtShow = document.querySelectorAll(ROW).length;
              }),
            );
          }, 0);
        });
    });

  async function open() {
    const page = await browser!.newPage({ viewport: { width: 980, height: 700 } });
    await installHide(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${PAPERCUT_CHAT}`,
    );
    await page.getByText("Answer 40:", { exact: false }).waitFor({ timeout: 120_000 });
    // fixed-wait: a settled page (the deferred history mounts a few frames after the first).
    await page.waitForTimeout(1500);
    return page;
  }

  type Node = { id: number; callFrame: { functionName: string; url: string; lineNumber: number }; children?: number[] };
  type Profile = { nodes: Node[]; samples: number[]; timeDeltas: number[]; startTime: number };
  /// Self time by function over the whole profile (it spans only the switch).
  const top = (profile: Profile, n: number) => {
    const byId = new Map(profile.nodes.map((node) => [node.id, node]));
    const self = new Map<string, number>();
    profile.samples.forEach((id, i) => {
      const frame = byId.get(id)!.callFrame;
      const key = `${frame.functionName || "(anonymous)"} ${frame.url.replace(/^.*\/src\//, "src/").replace(/\?.*$/, "")}:${frame.lineNumber + 1}`;
      self.set(key, (self.get(key) ?? 0) + (profile.timeDeltas[i] ?? 0) / 1000);
    });
    return [...self.entries()]
      .sort((a, b) => b[1] - a[1])
      .slice(0, n)
      .map(([k, ms]) => `${ms.toFixed(1).padStart(6)} ms  ${k}`);
  };

  /// Hidden for real: another tab of the same window in front, so the engine itself hides the chat
  /// (timers throttled, no frames), then shown again as the bench does (snappy-probe.js switchArm).
  /// Long animation frames and timer tasks between the show and the first frame are printed.
  async function realSwitches(engine: Browser, label: string) {
    const context = await engine.newContext({ viewport: { width: 1280, height: 1000 } });
    const page = await context.newPage();
    await page.addInitScript(() => {
      const w = window as unknown as Record<string, unknown>;
      const loaf: Record<string, unknown>[] = [];
      w.chatnftLoaf = loaf;
      try {
        new PerformanceObserver((list) => {
          for (const entry of list.getEntries()) loaf.push(entry.toJSON() as Record<string, unknown>);
        }).observe({ type: "long-animation-frame", buffered: false });
      } catch {}
      const tasks: { what: string; at: number; ms: number }[] = [];
      w.chatnftTasks = tasks;
      const timeout = window.setTimeout.bind(window);
      window.setTimeout = ((run: TimerHandler, ms?: number, ...rest: unknown[]) => {
        if (typeof run !== "function") return timeout(run, ms, ...rest);
        const where = (new Error().stack ?? "")
          .split("\n")
          .slice(2, 4)
          .join(" < ")
          .replace(/https?:\/\/[^/]+\/(@fs\/[^ ]*\/src\/|src\/)?/g, "");
        return timeout(
          (...args: unknown[]) => {
            const at = performance.now();
            (run as (...a: unknown[]) => void)(...args);
            const took = performance.now() - at;
            if (took > 0.5) tasks.push({ what: `setTimeout(${ms ?? 0}) ${where}`, at, ms: took });
            if (tasks.length > 2000) tasks.splice(0, 1000);
          },
          ms,
          ...rest,
        );
      }) as typeof window.setTimeout;
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${PAPERCUT_CHAT}`,
    );
    await page.getByText("Answer 40:", { exact: false }).waitFor({ timeout: 120_000 });
    // fixed-wait: a settled page.
    await page.waitForTimeout(1500);
    await page.evaluate(await Bun.file(path.join(webviews, "bench/snappy-probe.js")).text());
    const other = await context.newPage();
    for (let i = 0; i < 8; i++) {
      await other.bringToFront();
      const hidden = await page.evaluate(() => document.visibilityState);
      // fixed-wait: the bench's 0.6 s away (snappy-bench.py switch_once).
      await page.waitForTimeout(600);
      await page.evaluate(() =>
        (window as unknown as { __snappyProbe: { switchArm(): void } }).__snappyProbe.switchArm(),
      );
      await page.evaluate(() => {
        const w = window as unknown as { chatnftTasks: unknown[]; chatnftLoaf: unknown[] };
        w.chatnftTasks.length = 0;
        w.chatnftLoaf.length = 0;
      });
      await page.bringToFront();
      await page.waitForFunction(
        () =>
          (
            window as unknown as { __snappyProbe: { switchStatus(): { painted: boolean } } }
          ).__snappyProbe.switchStatus().painted,
        undefined,
        { timeout: 5000 },
      );
      // fixed-wait: the long animation frame entry lands after its frame.
      await page.waitForTimeout(300);
      const out = await page.evaluate(() => {
        const w = window as unknown as {
          __snappyProbe: { switchResult(): Record<string, number> };
          chatnftTasks: { what: string; at: number; ms: number }[];
          chatnftLoaf: {
            startTime: number;
            duration: number;
            renderStart: number;
            styleAndLayoutStart: number;
            blockingDuration: number;
            scripts: {
              invoker: string;
              sourceFunctionName: string;
              sourceURL: string;
              sourceCharPosition: number;
              startTime: number;
              duration: number;
              forcedStyleAndLayoutDuration: number;
            }[];
          }[];
        };
        const result = w.__snappyProbe.switchResult();
        return {
          result,
          tasks: w.chatnftTasks.map((t) => `${t.what} ${t.ms.toFixed(1)}ms @${t.at.toFixed(0)}`),
          loaf: w.chatnftLoaf.map(
            (e) =>
              `${e.duration.toFixed(0)}ms @${e.startTime.toFixed(0)} render+${(e.renderStart - e.startTime).toFixed(0)} layout+${(e.styleAndLayoutStart - e.startTime).toFixed(0)} [${e.scripts.map((s) => `${s.invoker} ${s.sourceFunctionName} ${s.sourceURL.replace(/^.*\/src\//, "src/").replace(/\?.*$/, "")}:${s.sourceCharPosition} @${s.startTime.toFixed(0)} ${s.duration.toFixed(0)}ms forced ${s.forcedStyleAndLayoutDuration.toFixed(0)}ms`).join(" | ")}]`,
          ),
          now: performance.now(),
        };
      });
      console.log(`real ${label} switch ${i} (hidden read ${hidden}): ${JSON.stringify(out.result)}`);
      for (const line of out.loaf) console.log(`real ${label} loaf: ${line}`);
      for (const line of out.tasks.slice(0, 15)) console.log(`real ${label} task: ${line}`);
      // fixed-wait: the deferred rows mount after the first frame back.
      await page.waitForTimeout(800);
    }
    await context.close();
  }

  describe("chat switch frame wait", () => {
    test("hidden for real behind another tab: the bench's switch", async () => {
      for (const channel of ["chromium", undefined]) {
        let engine: Browser | undefined;
        try {
          engine = await chromium.launch({ headless: true, ...(channel ? { channel } : {}) });
        } catch (error) {
          console.log(`real ${channel ?? "shell"}: no launch (${String(error).slice(0, 120)})`);
          continue;
        }
        try {
          await realSwitches(engine, channel ?? "shell");
        } finally {
          await engine.close();
        }
      }
    });
    test("what runs between the show's listeners and its first frame", async () => {
      const page = await open();
      const cdp = await page.context().newCDPSession(page);
      await cdp.send("Profiler.enable");
      await cdp.send("Profiler.setSamplingInterval", { interval: 100 });
      const results: Switch[] = [];
      for (let i = 0; i < 6; i++) {
        await page.evaluate(() => (window as unknown as { chatnftHide: (h: boolean) => void }).chatnftHide(true));
        // fixed-wait: the bench's 0.6 s away (snappy-bench.py switch_once), past the release task.
        await page.waitForTimeout(600);
        const profiled = i === 5;
        if (profiled) await cdp.send("Profiler.start");
        const result = (await page.evaluate(() =>
          (window as unknown as { chatnftSwitch: () => Promise<Switch> }).chatnftSwitch(),
        )) as Switch;
        if (profiled) {
          const { profile } = (await cdp.send("Profiler.stop")) as unknown as { profile: Profile };
          console.log(`switch profile (top self time, last switch):\n${top(profile, 30).join("\n")}`);
        }
        results.push(result);
        // fixed-wait: the deferred rows mount after the first frame back.
        await page.waitForTimeout(800);
      }
      for (const r of results)
        console.log(
          `switch: showWork ${r.showWorkMs.toFixed(1)} ms, frameWait ${r.frameWaitMs.toFixed(1)} ms, rows ${r.rowsAtShow}->${r.rowsAtFrame}, callbacks before ${r.callbacksBefore}, tasks before ${JSON.stringify(r.tasksBefore.map((t) => `${t.kind} ${t.ms.toFixed(1)}ms @${t.at.toFixed(1)}`))}`,
        );
      const last = results.at(-1)!;
      for (const entry of last.loaf as {
        duration: number;
        renderStart: number;
        styleAndLayoutStart: number;
        startTime: number;
        scripts: {
          invoker: string;
          sourceFunctionName: string;
          sourceURL: string;
          duration: number;
          forcedStyleAndLayoutDuration: number;
        }[];
      }[])
        console.log(
          `loaf: ${entry.duration.toFixed(0)} ms, render at +${(entry.renderStart - entry.startTime).toFixed(0)}, layout at +${(entry.styleAndLayoutStart - entry.startTime).toFixed(0)}; scripts ${JSON.stringify(entry.scripts.map((s) => `${s.invoker} ${s.sourceFunctionName} ${s.sourceURL.replace(/^.*\/src\//, "src/")} ${s.duration.toFixed(0)}ms forced ${s.forcedStyleAndLayoutDuration.toFixed(0)}ms`))}`,
        );
      expect(results.every((r) => r.rowsAtFrame > 0)).toBe(true);
      await page.close();
    });
  });
});
