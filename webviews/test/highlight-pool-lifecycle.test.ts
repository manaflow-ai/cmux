// Tests highlightPool deduplication, WatchedWorker idle/hidden suspension & transparent serialized
// setup replay (including lazy resolvedLanguages), and hidden AST cache trimming.
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { WatchedWorker } from "../src/agent-session/acpmux/conversation/highlightWatchdog";

type Msg = {
  type?: string;
  id?: string;
  requestType?: string;
  error?: string;
  resolvedLanguages?: Array<{ name: string; data: unknown }>;
  customExtensionsVersion?: number;
  customExtensionMap?: unknown;
  [key: string]: unknown;
};

class FakeWorker extends EventTarget {
  posted: Msg[] = [];
  terminated = false;
  constructor(public readonly url?: URL) {
    super();
  }
  postMessage(data: Msg) {
    this.posted.push(data);
  }
  terminate() {
    this.terminated = true;
  }
  reply(data: Msg) {
    this.dispatchEvent(new MessageEvent("message", { data }));
  }
  fail() {
    this.dispatchEvent(new Event("error"));
  }
}

class FakeClock {
  now = 0;
  private nextId = 1;
  private timers = new Map<number, { at: number; run: () => void }>();
  setTimeout = (run: () => void, ms: number): number => {
    const id = this.nextId++;
    this.timers.set(id, { at: this.now + ms, run });
    return id;
  };
  clearTimeout = (id: unknown): void => {
    this.timers.delete(id as number);
  };
  advance(ms: number): void {
    this.now += ms;
    while (true) {
      let earliest: [number, { at: number; run: () => void }] | undefined;
      for (const entry of this.timers.entries()) {
        if (entry[1].at <= this.now && (!earliest || entry[1].at < earliest[1].at)) {
          earliest = entry;
        }
      }
      if (!earliest) break;
      this.timers.delete(earliest[0]);
      earliest[1].run();
    }
  }
}

async function flushMicrotasks(turns = 8): Promise<void> {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
}

test("WatchedWorker suspends idle worker and replays initialize + lazy languages + options sequentially before queued jobs", () => {
  const workers: FakeWorker[] = [];
  const clock = new FakeClock();
  const forwarded: Msg[] = [];
  const watched = new WatchedWorker(
    () => {
      const w = new FakeWorker();
      workers.push(w);
      return w as unknown as Worker;
    },
    { clock },
  );
  watched.addEventListener("message", (event) => forwarded.push((event as MessageEvent).data as Msg));

  watched.postMessage({
    type: "initialize",
    id: "init-1",
    resolvedLanguages: [{ name: "typescript", data: "ts-grammar" }],
  });
  workers[0]!.reply({ type: "success", requestType: "initialize", id: "init-1" });
  watched.postMessage({ type: "set-render-options", id: "opts-1", renderOptions: { theme: "dark" } });
  workers[0]!.reply({ type: "success", requestType: "set-render-options", id: "opts-1" });
  watched.postMessage({
    type: "file",
    id: "job-1",
    file: { name: "a.rs" },
    resolvedLanguages: [{ name: "rust", data: "rs-grammar" }],
    customExtensionsVersion: 2,
    customExtensionMap: { rux: "rust" },
  });
  workers[0]!.reply({ type: "success", requestType: "file", id: "job-1" });
  expect(forwarded.map((m) => m.id)).toEqual(["init-1", "opts-1", "job-1"]);

  expect(watched.suspend()).toBe(true);
  expect(watched.suspended).toBe(true);
  expect(workers[0]!.terminated).toBe(true);

  forwarded.length = 0;
  watched.postMessage({ type: "file", id: "job-2", file: { name: "b.rs" } });
  expect(watched.suspended).toBe(false);
  expect(workers).toHaveLength(2);
  const w1 = workers[1]!;
  expect(w1.posted).toHaveLength(1);
  expect(w1.posted[0]!.type).toBe("initialize");
  expect(w1.posted[0]!.id).not.toBe("init-1");
  expect(w1.posted[0]!.resolvedLanguages?.map((l) => l.name)).toEqual(["typescript", "rust"]);
  expect(w1.posted[0]!.customExtensionsVersion).toBe(2);
  expect(w1.posted[0]!.customExtensionMap).toEqual({ rux: "rust" });

  w1.reply({ type: "success", requestType: "initialize", id: w1.posted[0]!.id });
  expect(forwarded).toHaveLength(0);
  expect(w1.posted).toHaveLength(2);
  expect(w1.posted[1]!.type).toBe("set-render-options");

  w1.reply({ type: "success", requestType: "set-render-options", id: w1.posted[1]!.id });
  expect(forwarded).toHaveLength(0);
  expect(w1.posted).toHaveLength(3);
  expect(w1.posted[2]!.id).toBe("job-2");

  w1.reply({ type: "success", requestType: "file", id: "job-2" });
  expect(forwarded.map((m) => m.id)).toEqual(["job-2"]);
  watched.terminate();
});

test("WatchedWorker defers suspend during active job and honors cancelPendingSuspend", () => {
  const workers: FakeWorker[] = [];
  const clock = new FakeClock();
  const watched = new WatchedWorker(
    () => {
      const w = new FakeWorker();
      workers.push(w);
      return w as unknown as Worker;
    },
    { clock },
  );

  watched.postMessage({ type: "initialize", id: "init-1" });
  workers[0]!.reply({ type: "success", requestType: "initialize", id: "init-1" });

  watched.postMessage({ type: "file", id: "job-1", file: { name: "a.ts" } });
  expect(watched.suspend()).toBe(false);
  expect(workers[0]!.terminated).toBe(false);

  watched.cancelPendingSuspend();
  workers[0]!.reply({ type: "success", requestType: "file", id: "job-1" });
  expect(workers[0]!.terminated).toBe(false);
  expect(watched.suspended).toBe(false);

  watched.postMessage({ type: "file", id: "job-2", file: { name: "b.ts" } });
  expect(watched.suspend()).toBe(false);
  workers[0]!.reply({ type: "success", requestType: "file", id: "job-2" });
  expect(workers[0]!.terminated).toBe(true);
  expect(watched.suspended).toBe(true);
  watched.terminate();
});

test("WatchedWorker idleSuspendMs suspends quiet worker automatically and resume error fails queued job cleanly", () => {
  const workers: FakeWorker[] = [];
  const clock = new FakeClock();
  const forwarded: Msg[] = [];
  const watched = new WatchedWorker(
    () => {
      const w = new FakeWorker();
      workers.push(w);
      return w as unknown as Worker;
    },
    { clock, idleSuspendMs: 5_000 },
  );
  watched.addEventListener("message", (event) => forwarded.push((event as MessageEvent).data as Msg));

  watched.postMessage({ type: "initialize", id: "init-1" });
  workers[0]!.reply({ type: "success", requestType: "initialize", id: "init-1" });
  clock.advance(4_999);
  expect(watched.suspended).toBe(false);
  clock.advance(1);
  expect(watched.suspended).toBe(true);
  expect(workers[0]!.terminated).toBe(true);

  forwarded.length = 0;
  watched.postMessage({ type: "file", id: "job-err", file: { name: "c.ts" } });
  workers[1]!.fail();
  expect(workers[1]!.terminated).toBe(true);
  expect(watched.suspended).toBe(true);
  expect(forwarded).toEqual([{ type: "error", id: "job-err", error: "the highlight worker failed to restart" }]);
  watched.terminate();
});

const scope = globalThis as Record<string, unknown>;
const savedGlobals = [
  "window",
  "document",
  "location",
  "Worker",
  "MutationObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "setTimeout",
  "clearTimeout",
] as const;
const snapshotGlobals = () => savedGlobals.map((k) => [k, k in scope, scope[k]] as const);
let restoreList: ReturnType<typeof snapshotGlobals> | undefined;

afterEach(() => {
  if (!restoreList) return;
  for (const [k, had, val] of restoreList) {
    if (had) scope[k] = val;
    else delete scope[k];
  }
  restoreList = undefined;
});

test("paneHighlightPool unifies default/none pools, suspends hidden workers after grace, and trims AST caches to 32 MRU entries", async () => {
  restoreList = snapshotGlobals();
  const clock = new FakeClock();
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "cmux-page://cmux.agent/" });
  Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => false });
  Object.defineProperty(dom.window.document, "visibilityState", { configurable: true, get: () => "visible" });
  const created: FakeWorker[] = [];
  class MockWorker extends FakeWorker {
    constructor(url: URL) {
      super(url);
      created.push(this);
    }
    override postMessage(data: Msg) {
      super.postMessage(data);
      if (data.type === "initialize" && data.id) {
        queueMicrotask(() => this.reply({ type: "success", requestType: "initialize", id: data.id }));
      }
    }
  }
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    location: dom.window.location,
    Worker: MockWorker,
    MutationObserver: dom.window.MutationObserver,
    requestAnimationFrame: (run: FrameRequestCallback) => clock.setTimeout(() => run(clock.now), 0),
    cancelAnimationFrame: (id: number) => clock.clearTimeout(id),
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });

  const mod = await import(`../src/agent-session/acpmux/conversation/highlightPool.ts?${Math.random()}`);
  mod.highlightHiddenSuspend.ms = 15_000;
  mod.highlightIdleSuspend.ms = 0;

  const poolDefault = mod.paneHighlightPool();
  const poolNone = mod.paneHighlightPool("none", "typescript");
  expect(poolDefault).toBeDefined();
  expect(poolDefault).toBe(poolNone);

  await poolDefault!.initialize();
  expect(created).toHaveLength(2);
  expect(mod.highlightPoolStats()).toEqual({ pools: 1, workers: 2, suspended: 0 });

  const { fileCache, diffCache } = poolDefault!.inspectCaches();
  for (let i = 0; i < 100; i += 1) fileCache.set(`f-${i}`, { result: { i }, options: {} } as never);
  for (let i = 0; i < 80; i += 1) diffCache.set(`d-${i}`, { result: { i }, options: {} } as never);

  // Brief hide (< 15s grace) canceled before grace elapses does NOT suspend workers or trim caches.
  dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "");
  await flushMicrotasks();
  clock.advance(14_999);
  expect(mod.highlightPoolStats().suspended).toBe(0);
  dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
  await flushMicrotasks();
  clock.advance(20_000);
  expect(mod.highlightPoolStats().suspended).toBe(0);
  expect(fileCache.size).toBe(100);
  expect(diffCache.size).toBe(80);

  // Sustained hide (>= 15s grace) suspends all workers and trims both caches to 32 MRU entries.
  dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "");
  await flushMicrotasks();
  clock.advance(15_000);
  expect(mod.highlightPoolStats()).toEqual({ pools: 1, workers: 2, suspended: 2 });
  expect(created.every((w) => w.terminated)).toBe(true);
  expect(fileCache.size).toBe(mod.HIDDEN_HIGHLIGHT_CACHE_ENTRIES);
  expect(diffCache.size).toBe(mod.HIDDEN_HIGHLIGHT_CACHE_ENTRIES);
  expect(fileCache.has("f-99")).toBe(true);
  expect(fileCache.has("f-68")).toBe(true);
  expect(fileCache.has("f-0")).toBe(false);
  expect(diffCache.has("d-79")).toBe(true);
  expect(diffCache.has("d-0")).toBe(false);

  // pagehide trims caches immediately without waiting for the grace timer.
  dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
  await flushMicrotasks();
  for (let i = 0; i < 60; i += 1) fileCache.set(`p-${i}`, { result: { i }, options: {} } as never);
  dom.window.dispatchEvent(new dom.window.Event("pagehide"));
  expect(fileCache.size).toBe(mod.HIDDEN_HIGHLIGHT_CACHE_ENTRIES);
  expect(fileCache.has("p-59")).toBe(true);
  expect(fileCache.has("p-0")).toBe(false);

  poolDefault!.terminate();
  dom.window.close();
});
