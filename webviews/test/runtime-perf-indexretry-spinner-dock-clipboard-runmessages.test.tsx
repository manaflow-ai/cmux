import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { HomeRunStep } from "../src/pages/home-channels/types";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type TimerRecord = { id: number; delay: number; cleared: boolean; fn: () => void };

function setupDom(html: string) {
  const dom = new JSDOM(html, { url: "https://cmux.test/" });
  const { window } = dom;
  const raf = ((cb: FrameRequestCallback) => {
    void cb;
    return 1;
  }) as typeof window.requestAnimationFrame;
  const caf = ((id: number) => {
    void id;
  }) as typeof window.cancelAnimationFrame;
  (window as unknown as Record<string, unknown>).requestAnimationFrame = raf;
  (window as unknown as Record<string, unknown>).cancelAnimationFrame = caf;
  const scope = globalThis as Record<string, unknown>;
  const globals: Record<string, unknown> = {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    HTMLDivElement: window.HTMLDivElement,
    SVGElement: window.SVGElement,
    Element: window.Element,
    Node: window.Node,
    Event: window.Event,
    CustomEvent: window.CustomEvent,
    KeyboardEvent: window.KeyboardEvent,
    MutationObserver: window.MutationObserver,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    getComputedStyle: window.getComputedStyle.bind(window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
  return { dom, saved };
}

function installVisibilityStub(doc: Document) {
  let hidden = false;
  let added = 0;
  let removed = 0;
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  const origAdd = doc.addEventListener.bind(doc);
  const origRemove = doc.removeEventListener.bind(doc);
  doc.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") added += 1;
    return origAdd(type, listener, opts as AddEventListenerOptions);
  }) as typeof doc.addEventListener;
  doc.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") removed += 1;
    return origRemove(type, listener, opts as AddEventListenerOptions);
  }) as typeof doc.removeEventListener;
  return {
    setHidden(next: boolean, win: { Event: typeof Event }) {
      hidden = next;
      doc.dispatchEvent(new win.Event("visibilitychange"));
    },
    counts: () => ({ added, removed }),
  };
}

describe("Wave 4K runtime perf regressions", () => {
  test("retryIndexWhileOpen hibernates backoff timer while hidden, resumes on reveal, and detaches on finish/stop", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    const timers: TimerRecord[] = [];
    let nextId = 1;
    const fakeTimers = {
      setTimeout: (fn: () => void, ms: number) => {
        const rec: TimerRecord = { id: nextId++, delay: ms, cleared: false, fn };
        timers.push(rec);
        return rec.id;
      },
      clearTimeout: (id: unknown) => {
        const rec = timers.find((entry) => entry.id === Number(id));
        if (rec) rec.cleared = true;
      },
    };
    try {
      const { retryIndexWhileOpen } = await importWithDom(
        () => import("../src/agent-session/acpmux/threadMinimap/indexRetry"),
      );
      let asks = 0;
      const stop = retryIndexWhileOpen(
        async () => {
          asks += 1;
          return asks >= 2;
        },
        { timers: fakeTimers, random: () => 0 },
      );
      await Promise.resolve();
      await Promise.resolve();
      expect(asks).toBe(1);
      expect(timers.length).toBe(1);
      expect(vis.counts().added).toBe(1);

      // Hide cancels pending retry timer
      vis.setHidden(true, dom.window);
      expect(timers[0]!.cleared).toBe(true);

      // Reveal runs next ask immediately, succeeds, and detaches visibility listener
      vis.setHidden(false, dom.window);
      await Promise.resolve();
      await Promise.resolve();
      expect(asks).toBe(2);
      expect(vis.counts().removed).toBe(1);
      stop();

      // Start while hidden -> defers first ask until reveal, stop detaches cleanly
      vis.setHidden(true, dom.window);
      let hiddenAsks = 0;
      const stopHidden = retryIndexWhileOpen(
        async () => {
          hiddenAsks += 1;
          return false;
        },
        { timers: fakeTimers, random: () => 0 },
      );
      expect(hiddenAsks).toBe(0);
      expect(vis.counts().added).toBe(2);
      stopHidden();
      expect(vis.counts().removed).toBe(2);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("Spinner disconnects IntersectionObserver and pauses compositor animation while page is hidden", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body><div id='root'></div></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    let observed = 0;
    let disconnected = 0;
    let lastCb: IntersectionObserverCallback | undefined;
    class FakeIO {
      constructor(cb: IntersectionObserverCallback) {
        lastCb = cb;
      }
      observe() {
        observed += 1;
      }
      unobserve() {}
      disconnect() {
        disconnected += 1;
      }
    }
    (dom.window as unknown as Record<string, unknown>).IntersectionObserver = FakeIO;

    let root: ReturnType<typeof createRoot> | null = null;
    try {
      const { Spinner } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/Spinner"));
      const host = dom.window.document.getElementById("root")!;
      root = createRoot(host);
      await act(async () => {
        root!.render(<Spinner loading={false} look="arc" />);
      });
      const svg = host.querySelector("svg")!;
      expect(observed).toBe(1);
      expect(vis.counts().added).toBe(1);

      // Hide tab -> disconnects IO and marks spinner offscreen
      vis.setHidden(true, dom.window);
      expect(disconnected).toBe(1);
      expect(svg.hasAttribute("data-spinner-offscreen")).toBe(true);

      // Reveal tab -> re-observes target and clears offscreen on intersecting delivery
      vis.setHidden(false, dom.window);
      expect(observed).toBe(2);
      lastCb?.(
        [{ target: svg, isIntersecting: true } as unknown as IntersectionObserverEntry],
        {} as IntersectionObserver,
      );
      expect(svg.hasAttribute("data-spinner-offscreen")).toBe(false);

      await act(async () => {
        root!.unmount();
      });
      root = null;
      expect(vis.counts().removed).toBe(1);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useNativeSourceFiles hibernates failure clear timer while hidden and detaches visibility listener", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body><div id='root'></div></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    const timers: TimerRecord[] = [];
    let nextId = 1;
    let fakeNow = 20_000;
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const origDateNow = Date.now;
    globalThis.setTimeout = ((fn: () => void, delay?: number) => {
      const rec: TimerRecord = { id: nextId++, delay: Number(delay ?? 0), cleared: false, fn };
      timers.push(rec);
      return rec.id as unknown as ReturnType<typeof setTimeout>;
    }) as typeof setTimeout;
    globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
      const rec = timers.find((entry) => entry.id === Number(id));
      if (rec) rec.cleared = true;
    }) as typeof clearTimeout;
    Date.now = () => fakeNow;

    let root: ReturnType<typeof createRoot> | null = null;
    try {
      const { useNativeSourceFiles } = await importWithDom(
        () => import("../src/agent-session/acpmux/session-info/native/useNativeSourceFiles"),
      );
      let api: ReturnType<typeof useNativeSourceFiles> | undefined;
      function Harness() {
        api = useNativeSourceFiles(() => Promise.reject(new Error("boom")), ((k: string) => k) as never);
        return <div />;
      }
      const host = dom.window.document.getElementById("root")!;
      root = createRoot(host);
      await act(async () => {
        root!.render(<Harness />);
      });
      await act(async () => {
        await api!.open?.("/a.ts");
      });
      expect(api!.failures["/a.ts"]).toBe("boom");
      expect(timers.length).toBe(1);
      expect(vis.counts().added).toBe(1);

      // Hide cancels pending clear timer
      vis.setHidden(true, dom.window);
      expect(timers[0]!.cleared).toBe(true);

      // Advance past 4000ms while hidden, then reveal -> clears failure and detaches listener
      fakeNow += 4500;
      await act(async () => {
        vis.setHidden(false, dom.window);
      });
      expect(api!.failures["/a.ts"]).toBeUndefined();
      expect(vis.counts().removed).toBe(1);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      Date.now = origDateNow;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("runMessages skips JSON.stringify for ordinary tools and classifies send_message and report notes", async () => {
    const { stepActivity, stepMessage } = await importWithDom(() => import("../src/pages/home-channels/runMessages"));
    let stringified = 0;
    const poisonInput = {
      path: "/src/app.ts",
      extra: {
        toJSON() {
          stringified += 1;
          return "heavy";
        },
      },
    };
    const ordinaryStep: HomeRunStep = {
      id: "s1",
      seq: 1,
      rev: 1,
      at: 100,
      kind: "tool",
      status: "done",
      attachments: [],
      links: [],
      tool: {
        name: "Bash",
        title: "Run ls",
        kind: "execute",
        input: { command: "ls -la", ...poisonInput },
        files: [{ path: "/src/app.ts", line: 10 }],
      },
    };
    const item = stepActivity(ordinaryStep);
    expect(stringified).toBe(0);
    expect(item.tool?.inputSummary).toBe("ls -la");
    expect(item.tool?.locations).toEqual([{ path: "/src/app.ts", line: 10 }]);
    expect(item.tool?.diffs).toEqual([]);

    const sendStep: HomeRunStep = {
      id: "s2",
      seq: 2,
      rev: 1,
      at: 200,
      kind: "tool",
      status: "done",
      attachments: [],
      links: [],
      tool: {
        name: "send_message",
        kind: "other",
        input: { to: "worker-1", message: "hello there" },
        files: [],
      },
    };
    const msg = stepMessage(sendStep);
    expect(msg && "sent" in msg ? msg.sent.text : undefined).toBe("hello there");

    const noteMsg = stepMessage({
      id: "report:a1",
      seq: 3,
      rev: 1,
      at: 300,
      kind: "note",
      status: "done",
      attachments: [],
      links: [],
      text: "[a1] finished build",
    });
    expect(noteMsg).toEqual({ from: "a1", text: "finished build" });
  });

  test("richClipboard htmlMarkdown preserves bold/italic/links/tables without childNodes spread", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body></body></html>");
    try {
      const { copyHref, htmlMarkdown } = await importWithDom(() => import("../src/agent-session/acpmux/richClipboard"));
      expect(copyHref("mailto:ops@example.com")).toBe("mailto:ops@example.com");
      expect(copyHref("javascript:alert(1)")).toBeUndefined();
      const md = htmlMarkdown(
        '<p><span style="font-weight:700">Bold</span> and <span style="font-style:italic">Ital</span></p>' +
          "<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>",
      );
      expect(md).toBe("**Bold** and *Ital*\n\n| A | B |\n| --- | --- |\n| 1 | 2 |");
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("cardHeight uses O(1) STEP_BY_SIZE lookup and estimates permission cards consistently", async () => {
    const { cardLetterSpacing, permissionCardHeight } = await importWithDom(
      () => import("../src/agent-session/acpmux/permissions/cardHeight"),
    );
    expect(typeof cardLetterSpacing(13)).toBe("number");
    expect(cardLetterSpacing(9999)).toBe(0);
    const height = permissionCardHeight(
      {
        id: "p1",
        toolName: "Bash",
        title: "Run tests",
        options: [
          { optionId: "allow", kind: "allow_once", name: "Allow" },
          { optionId: "deny", kind: "reject_once", name: "Deny" },
        ],
      } as never,
      520,
    );
    expect(height).toBeGreaterThan(40);
  });

  test("chatChipMemory, presentation, and viewer-prefs sanitize and persist cleanly", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body></body></html>");
    const store = new Map<string, string>();
    const fakeStorage = {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => void store.set(k, v),
      removeItem: (k: string) => void store.delete(k),
    };
    const scope = globalThis as Record<string, unknown>;
    const hadLocalStorage = "localStorage" in scope;
    const origLocalStorage = scope.localStorage;
    Object.defineProperty(globalThis, "localStorage", { configurable: true, value: fakeStorage });
    Object.defineProperty(dom.window, "localStorage", { configurable: true, value: fakeStorage });
    try {
      const { forgetChatChipsCacheForTests, loadChatChips, rememberChatChips } = await importWithDom(
        () => import("../src/agent-session/acpmux/chatChipMemory"),
      );
      const { readDetail, resetDetails, setDetail } = await importWithDom(
        () => import("../src/pages/home-channels/presentation"),
      );
      const { sanitizeViewerPrefs } = await importWithDom(() => import("../src/viewer-prefs"));

      forgetChatChipsCacheForTests();
      rememberChatChips("chat-1", { harness: "claude", model: "opus", effort: "high" });
      expect(loadChatChips("chat-1")).toEqual({ harness: "claude", model: "opus", effort: "high" });
      forgetChatChipsCacheForTests();

      resetDetails();
      setDetail("conv-1", "thinking");
      expect(readDetail("conv-1")).toBe("thinking");
      resetDetails();

      expect(
        sanitizeViewerPrefs({
          layout: "split",
          wordWrap: true,
          lineNumbers: false,
          groupByKind: "nope",
        }),
      ).toEqual({ layout: "split", wordWrap: true, lineNumbers: false });
    } finally {
      if (hadLocalStorage)
        Object.defineProperty(globalThis, "localStorage", { configurable: true, value: origLocalStorage });
      else delete scope.localStorage;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("EarlyFrames claims matching asks, holds events, and rewrites reply ids without array helpers", async () => {
    const { EarlyFrames } = await importWithDom(() => import("../src/agent-session/acpmux/chatSnapshot/earlyWire"));
    const delivered: string[] = [];
    const wire = {
      now: () => 1000,
      session: "s1",
      settledCapable: true,
      asks: [{ id: 1, method: "_acpmux/attach", params: JSON.stringify({ sessionId: "s1" }), at: 950 }],
      inbox: [],
    };
    const frames = new EarlyFrames(wire as never, (frame) => delivered.push(frame));
    expect(frames.done).toBe(false);
    frames.incoming(JSON.stringify({ id: 1, result: { ok: true } }));
    frames.incoming(JSON.stringify({ method: "_acpmux/event", params: { sessionId: "s1", seq: 1 } }));
    expect(delivered.length).toBe(0);

    const claimed = frames.outgoing(JSON.stringify({ id: 42, method: "_acpmux/attach", params: { sessionId: "s1" } }));
    expect(claimed).toBe(true);
    await Promise.resolve();
    expect(delivered.length).toBe(2);
    expect(JSON.parse(delivered[0]!).id).toBe(42);
    expect(JSON.parse(delivered[1]!).params.seq).toBe(1);
    expect(frames.done).toBe(true);
  });
});
