import { afterEach, describe, expect, test } from "bun:test";
import { WebKitDiffTransport } from "../src/diff/transport";
import { GitHubStore } from "../src/pages/github/store";
import { GitHubOps } from "../src/pages/github/types";
import type { PageClient } from "../src/pages/shared/pageClient";
import {
  boundedNativeText,
  dispatchNativeRowTool,
  fitNativeRowMenus,
  nativeRowToolBindings,
  nativeVisibleText,
  onNativeRowToolInvocation,
  receiveNativeRowToolInvocation,
  type RowToolBinding,
} from "../src/agent-session/acpmux/header/nativeRowTools";
import {
  DEVICE_KINDS,
  DEVICE_SYMBOLS,
  deviceKindOfSymbol,
  deviceKindsFromStatus,
  knownDeviceKind,
  noteDeviceKinds,
  resetDeviceKinds,
} from "../src/ui/deviceKinds";
import { loadChiefFace, setChiefFaceHost } from "../src/agent-session/acpmux/chiefFace";
import { onPageVisibilityChange } from "../src/ui/visibleInterval";
import { INTERFACE_SCALE_EVENT, onInterfaceScaleChange } from "../src/ui/interfaceScale";

async function flushMicrotasks(turns = 8): Promise<void> {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
}

afterEach(() => {
  resetDeviceKinds();
  setChiefFaceHost(undefined);
});

describe("Wave 115: 120Hz hot-path optimizations", () => {
  test("WebKitDiffTransport COW listener dispatch handles 1, N, and mid-dispatch unsubscribe", () => {
    const prevWindow = (globalThis as { window?: unknown }).window;
    const win: Record<string, unknown> = {};
    (globalThis as { window?: unknown }).window = win;
    try {
      const transport = new WebKitDiffTransport(
        { postMessage: async () => ({ id: "1", version: 1, result: { type: "sessionClosed" } }) as never },
        1,
      );
      const bridge = win.cmuxDiffBridge as { receive(ev: unknown): void };
      const seen: string[] = [];

      const unsub1 = transport.subscribe((ev) => seen.push(`a:${(ev as { type: string }).type}`));
      bridge.receive({ type: "first" });
      expect(seen).toEqual(["a:first"]);

      let unsub3 = () => {};
      const unsub2 = transport.subscribe((ev) => {
        seen.push(`b:${(ev as { type: string }).type}`);
        unsub3();
      });
      unsub3 = transport.subscribe((ev) => seen.push(`c:${(ev as { type: string }).type}`));

      bridge.receive({ type: "second" });
      expect(seen).toEqual(["a:first", "a:second", "b:second"]);

      bridge.receive({ type: "third" });
      expect(seen).toEqual(["a:first", "a:second", "b:second", "a:third", "b:third"]);

      unsub1();
      unsub2();
      transport.close();
      expect(win.cmuxDiffBridge).toBeUndefined();
    } finally {
      (globalThis as { window?: unknown }).window = prevWindow;
    }
  });

  test("GitHubStore COW listeners and __proto__-safe reloadPatches", async () => {
    let inspectCount = 0;
    const patchCalls: string[] = [];
    const client: PageClient = {
      async call<T>(op: string, params?: Record<string, unknown>): Promise<T> {
        if (op === GitHubOps.inspect) {
          inspectCount += 1;
          return {
            pullRequest: {
              number: 42,
              title: "Perf",
              state: "open",
              url: "https://github.com/org/repo/pull/42",
              updatedAt: `2026-12-29T00:00:0${inspectCount}Z`,
            },
            reading: false,
            fetchedAt: 1000 + inspectCount,
          } as T;
        }
        if (op === GitHubOps.details) {
          return { details: { body: "hello", headCommit: `sha${inspectCount}`, conversation: [] } } as T;
        }
        if (op === GitHubOps.checks) {
          return { checks: { head: `sha${inspectCount}`, settled: true, jobs: [] }, reading: false } as T;
        }
        if (op === GitHubOps.diffFile) {
          const file = String(params?.file ?? "");
          patchCalls.push(file);
          return { patch: `@@ ${file} @@` } as T;
        }
        return {} as T;
      },
      async subscribe() {
        return () => {};
      },
      handle() {
        return () => {};
      },
    };

    const store = new GitHubStore(client, () => false);
    let hitsA = 0;
    let hitsB = 0;
    let unsubB = () => {};
    const unsubA = store.subscribe(() => {
      hitsA += 1;
      if (hitsA === 2) unsubB();
    });
    unsubB = store.subscribe(() => {
      hitsB += 1;
    });

    await store.route("#/pull?url=https://github.com/org/repo/pull/42");
    await flushMicrotasks();
    expect(hitsA).toBeGreaterThanOrEqual(2);
    expect(hitsB).toBe(1);

    // Open both a normal file and a literal "__proto__" path, then trigger reloadPatches via a new updatedAt.
    store.toggleFile("src/a.ts");
    store.toggleFile("__proto__");
    await flushMicrotasks();
    expect(Object.hasOwn(store.getSnapshot().patches, "__proto__")).toBe(true);
    expect(Object.getPrototypeOf(store.getSnapshot().patches)).toBe(Object.prototype);

    patchCalls.length = 0;
    await store.ask();
    await flushMicrotasks();
    expect(patchCalls).toContain("src/a.ts");
    expect(patchCalls).toContain("__proto__");
    expect(Object.hasOwn(store.getSnapshot().patches, "__proto__")).toBe(true);
    expect(Object.getPrototypeOf(store.getSnapshot().patches)).toBe(Object.prototype);

    unsubA();
    store.stop();
  });

  test("nativeRowTools text bounds, fixed-first menu fitting, dispatch, and COW invocation listeners", () => {
    expect(boundedNativeText("  short label  ")).toBe("short label");
    expect(boundedNativeText("   ", "fallback")).toBe("f");
    expect(boundedNativeText("a".repeat(80)).length).toBe(64);
    expect(nativeVisibleText("PR #91150")).toBe("PR #91150");
    expect(nativeVisibleText("line1\nline2")).toBe("line1 line2");
    const longBranch = "feature/very-long-branch-name-that-exceeds-visible-budget";
    const visible = nativeVisibleText(longBranch);
    expect(visible.length).toBeLessThanOrEqual(32);
    expect(visible).toContain("…");
    expect(visible.startsWith("feature/")).toBe(true);
    expect(visible.endsWith("budget")).toBe(true);

    // Fixed priority bindings reserve aggregate budget before variable bindings while keeping order.
    const makeItems = (prefix: string, count: number) =>
      Array.from({ length: count }, (_, i) => ({ id: `${prefix}-${i}`, label: `${prefix} ${i}`, enabled: true }));
    const bindings: RowToolBinding[] = [
      {
        tool: { id: "var1", symbol: "star", label: "Var 1", enabled: true, toggled: false, menu: makeItems("v1", 32) },
        menuPriority: "variable",
      },
      {
        tool: {
          id: "fix1",
          symbol: "star",
          label: "Fix 1",
          enabled: true,
          toggled: false,
          menu: makeItems("f1", 20),
        },
        menuPriority: "fixed",
      },
    ];
    const fitted = fitNativeRowMenus(bindings);
    expect(fitted[0]!.tool.id).toBe("var1");
    expect(fitted[1]!.tool.id).toBe("fix1");
    expect(fitted[1]!.tool.menu?.length).toBe(20);
    expect(fitted[0]!.tool.menu?.length).toBe(32);

    const ran: string[] = [];
    const built = nativeRowToolBindings(
      [{ id: "copy" as never, icon: "copy", label: "Copy", run: () => ran.push("copy") }],
      { id: "summary", label: "Summary", toggled: true, run: () => ran.push("summary") },
      undefined,
      undefined,
      undefined,
      true,
    );
    expect(built.every((b) => b.tool.glass === true)).toBe(true);
    dispatchNativeRowTool({ id: "copy" }, built);
    dispatchNativeRowTool({ id: "summary" }, built);
    expect(ran).toEqual(["copy", "summary"]);

    const events: unknown[] = [];
    let unsub2 = () => {};
    const unsub1 = onNativeRowToolInvocation((v) => {
      events.push(["1", v]);
      unsub2();
    });
    unsub2 = onNativeRowToolInvocation((v) => events.push(["2", v]));
    receiveNativeRowToolInvocation("ping");
    expect(events).toEqual([["1", "ping"]]);
    unsub1();
  });

  test("deviceKinds O(1) symbol lookup, __proto__ safety, and no-op status dedupe", () => {
    for (const kind of DEVICE_KINDS) {
      expect(deviceKindOfSymbol(DEVICE_SYMBOLS[kind])).toBe(kind);
    }
    expect(deviceKindOfSymbol("unknown.symbol")).toBeUndefined();
    expect(deviceKindOfSymbol(123)).toBeUndefined();

    const parsed = deviceKindsFromStatus({
      device: DEVICE_KINDS[0],
      peers: [{ name: "alpha", url: "wss://cloud.example/ws" }, { name: "__proto__", transport: "ws" }, null],
    });
    expect(parsed.local).toBe(DEVICE_KINDS[0]);
    expect(parsed.peers.alpha).toBe("cloud");
    expect(Object.hasOwn(parsed.peers, "__proto__")).toBe(true);
    expect(Object.getPrototypeOf(parsed.peers)).toBe(Object.prototype);

    noteDeviceKinds({
      device: DEVICE_KINDS[0],
      peers: [
        { name: "alpha", url: "wss://cloud.example/ws" },
        { name: "__proto__", transport: "ws" },
      ],
    });
    expect(knownDeviceKind()).toBe(DEVICE_KINDS[0]);
    expect(knownDeviceKind("alpha")).toBe("cloud");
    expect(knownDeviceKind("__proto__")).toBe("cloud");
    expect(knownDeviceKind("toString")).toBeUndefined();
  });

  test("chiefFace skips empty replies and caches valid replies without Object.keys", async () => {
    let calls = 0;
    setChiefFaceHost(async (_method, params) => {
      calls += 1;
      if (params.chief === "empty") return { name: "   ", src: "https://not-data", text: "" };
      return { name: "  Chief Alpha ", src: "data:image/png;base64,AA==", text: " CA " };
    });

    expect(await loadChiefFace("empty")).toBeUndefined();
    expect(await loadChiefFace("empty")).toBeUndefined();
    expect(calls).toBe(2);

    const alpha = await loadChiefFace("alpha");
    expect(alpha).toEqual({ name: "Chief Alpha", src: "data:image/png;base64,AA==", text: "CA" });
  });

  test("visibleInterval COW snapshot skips unsubscribed listeners mid-dispatch", () => {
    const listeners = new Map<string, Set<() => void>>();
    let hidden = false;
    const fakeDoc = {
      documentElement: {
        hasAttribute: () => hidden,
      },
      get visibilityState() {
        return hidden ? "hidden" : "visible";
      },
      addEventListener(type: string, fn: () => void) {
        let set = listeners.get(type);
        if (!set) {
          set = new Set();
          listeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: () => void) {
        listeners.get(type)?.delete(fn);
      },
    } as unknown as Document;

    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = onPageVisibilityChange((h) => {
      seen.push(`1:${h}`);
      unsub2();
    }, fakeDoc);
    unsub2 = onPageVisibilityChange((h) => seen.push(`2:${h}`), fakeDoc);

    hidden = true;
    for (const fn of listeners.get("visibilitychange") ?? []) fn();
    expect(seen).toEqual(["1:true"]);

    hidden = false;
    for (const fn of listeners.get("visibilitychange") ?? []) fn();
    expect(seen).toEqual(["1:true", "1:false"]);

    unsub1();
  });

  test("interfaceScale COW snapshot skips unsubscribed listeners mid-dispatch", () => {
    const listeners = new Map<string, Set<() => void>>();
    const fakeWin = {
      addEventListener(type: string, fn: () => void) {
        let set = listeners.get(type);
        if (!set) {
          set = new Set();
          listeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: () => void) {
        listeners.get(type)?.delete(fn);
      },
    } as unknown as Window;

    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = onInterfaceScaleChange(() => {
      seen.push("1");
      unsub2();
    }, fakeWin);
    unsub2 = onInterfaceScaleChange(() => seen.push("2"), fakeWin);

    for (const fn of listeners.get(INTERFACE_SCALE_EVENT) ?? []) fn();
    expect(seen).toEqual(["1"]);

    for (const fn of listeners.get(INTERFACE_SCALE_EVENT) ?? []) fn();
    expect(seen).toEqual(["1", "1"]);

    unsub1();
  });
});
