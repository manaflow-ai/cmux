import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type TimerRecord = { id: number; delay: number; cleared: boolean; fn: () => void };

function setupDom(html = '<!doctype html><html><body><div id="root"></div></body></html>') {
  const dom = new JSDOM(html, { url: "https://cmux.test/" });
  const { window } = dom;
  const scope = globalThis as Record<string, unknown>;
  const globals: Record<string, unknown> = {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    HTMLDivElement: window.HTMLDivElement,
    Element: window.Element,
    Node: window.Node,
    Event: window.Event,
    CustomEvent: window.CustomEvent,
    KeyboardEvent: window.KeyboardEvent,
    MutationObserver: window.MutationObserver,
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
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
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
    setHidden(next: boolean) {
      hidden = next;
      doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
    },
    counts: () => ({ added, removed }),
  };
}

function installFakeTimers(win?: Pick<Window, "setTimeout" | "clearTimeout">) {
  let now = 20_000;
  let nextId = 1;
  const records: TimerRecord[] = [];
  const origSet = globalThis.setTimeout;
  const origClear = globalThis.clearTimeout;
  const origDateNow = Date.now;
  const origWinSet = win?.setTimeout;
  const origWinClear = win?.clearTimeout;

  const setFn = ((fn: (...args: unknown[]) => void, delay = 0) => {
    const rec: TimerRecord = {
      id: nextId++,
      delay: Number(delay),
      cleared: false,
      fn: () => {
        rec.cleared = true;
        fn();
      },
    };
    records.push(rec);
    return rec.id;
  }) as unknown as typeof setTimeout;
  const clearFn = ((id: number) => {
    const rec = records.find((r) => r.id === id);
    if (rec) rec.cleared = true;
  }) as unknown as typeof clearTimeout;

  globalThis.setTimeout = setFn;
  globalThis.clearTimeout = clearFn;
  Date.now = () => now;
  if (win) {
    (win as unknown as Record<string, unknown>).setTimeout = setFn;
    (win as unknown as Record<string, unknown>).clearTimeout = clearFn;
  }

  return {
    records,
    active: () => records.filter((r) => !r.cleared),
    now: () => now,
    advance(ms: number) {
      now += ms;
    },
    fireLast() {
      const active = records.filter((r) => !r.cleared);
      const last = active[active.length - 1];
      if (!last) return;
      last.fn();
    },
    restore() {
      globalThis.setTimeout = origSet;
      globalThis.clearTimeout = origClear;
      Date.now = origDateNow;
      if (win) {
        (win as unknown as Record<string, unknown>).setTimeout = origWinSet;
        (win as unknown as Record<string, unknown>).clearTimeout = origWinClear;
      }
    },
  };
}

describe("Wave 4O: parked-tab hibernation & hot-path allocation cuts", () => {
  test(
    "escapeStop hibernates armed timer, guards early wakes, and detaches listeners while hidden",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      let timers: ReturnType<typeof installFakeTimers> | undefined;
      let root: ReturnType<typeof createRoot> | undefined;
      let winKeyAdds = 0;
      let winKeyRemoves = 0;
      const origWinAdd = dom.window.addEventListener.bind(dom.window);
      const origWinRemove = dom.window.removeEventListener.bind(dom.window);
      dom.window.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
        if (type === "keydown") winKeyAdds += 1;
        return origWinAdd(type, fn, opts as AddEventListenerOptions);
      }) as typeof dom.window.addEventListener;
      dom.window.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
        if (type === "keydown") winKeyRemoves += 1;
        return origWinRemove(type, fn, opts as AddEventListenerOptions);
      }) as typeof dom.window.removeEventListener;

      try {
        const { ESCAPE_STOP_WINDOW_MS, useEscapeStop } = await importWithDom(
          () => import("../src/agent-session/acpmux/escapeStop"),
        );
        root = createRoot(dom.window.document.getElementById("root")!);
        timers = installFakeTimers(dom.window);
        let state: { armed: boolean; press(repeat: boolean): void } | undefined;
        let stops = 0;
        function Probe({ pageEscape }: { pageEscape: boolean }) {
          state = useEscapeStop({
            stoppable: true,
            session: "c1",
            pageEscape,
            onStop: () => {
              stops += 1;
            },
          });
          return null;
        }

        await act(async () => {
          root!.render(<Probe pageEscape={true} />);
        });
        expect(winKeyAdds - winKeyRemoves).toBe(1);

        await act(async () => {
          state?.press(false);
        });
        expect(state?.armed).toBe(true);
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(ESCAPE_STOP_WINDOW_MS);

        // Early timer wake re-arms remaining window without disarming.
        timers.advance(400);
        await act(async () => {
          timers!.fireLast();
        });
        expect(state?.armed).toBe(true);
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(ESCAPE_STOP_WINDOW_MS - 400);

        // Hide: timer cleared AND window keydown listener detached.
        await act(async () => {
          vis.setHidden(true);
        });
        expect(timers.active().length).toBe(0);
        expect(winKeyAdds - winKeyRemoves).toBe(0);

        // Advance past window and reveal: disarms immediately with 0 timers.
        timers.advance(ESCAPE_STOP_WINDOW_MS);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(state?.armed).toBe(false);
        expect(stops).toBe(0);
        expect(timers.active().length).toBe(0);
        expect(winKeyAdds - winKeyRemoves).toBe(1);

        // Without pageEscape, expiring the armed timer immediately drops its visibility listener before unmount.
        await act(async () => {
          root!.render(<Probe pageEscape={false} />);
        });
        await act(async () => {
          state?.press(false);
        });
        expect(state?.armed).toBe(true);
        timers.advance(ESCAPE_STOP_WINDOW_MS);
        await act(async () => {
          timers!.fireLast();
        });
        expect(state?.armed).toBe(false);
        expect(vis.counts().added).toBeGreaterThan(0);
        expect(vis.counts().added).toBe(vis.counts().removed);

        await act(async () => {
          root!.unmount();
        });
        expect(winKeyAdds - winKeyRemoves).toBe(0);
        expect(vis.counts().added).toBe(vis.counts().removed);
      } finally {
        if (root) {
          await act(async () => {
            root!.unmount();
          });
        }
        timers?.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "CopyButton hibernates its Copied reset timer while hidden, re-arms remaining time, and unsubscribes on completion",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      let timers: ReturnType<typeof installFakeTimers> | undefined;
      let root: ReturnType<typeof createRoot> | undefined;
      try {
        const { CopyButton } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/CopyButton"));
        const { COPIED_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/conversation/copyButtonModel"),
        );
        root = createRoot(dom.window.document.getElementById("root")!);
        timers = installFakeTimers(dom.window);

        await act(async () => {
          root!.render(<CopyButton text="hello" label="Copy" copy={async () => true} />);
        });
        const btn = () => dom.window.document.querySelector("button")!;
        await act(async () => {
          btn().click();
          await Promise.resolve();
        });
        expect(btn().dataset.copied).toBe("true");
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(COPIED_MS);

        // Hide -> advance partially -> reveal re-arms exact remaining delay.
        await act(async () => {
          vis.setHidden(true);
        });
        expect(timers.active().length).toBe(0);
        timers.advance(250);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(btn().dataset.copied).toBe("true");
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(COPIED_MS - 250);

        // Hide past deadline -> reveal clears Copied immediately and drops visibility subscription.
        await act(async () => {
          vis.setHidden(true);
        });
        expect(timers.active().length).toBe(0);

        timers.advance(COPIED_MS);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(btn().dataset.copied).toBeUndefined();
        expect(timers.active().length).toBe(0);
        expect(vis.counts().added).toBeGreaterThan(0);
        expect(vis.counts().added).toBe(vis.counts().removed);

        await act(async () => {
          root!.unmount();
        });
        expect(vis.counts().added).toBe(vis.counts().removed);
      } finally {
        if (root) {
          await act(async () => {
            root!.unmount();
          });
        }
        timers?.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useHoverSubmenu hibernates close grace timer and detaches drag listeners while hidden",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      let timers: ReturnType<typeof installFakeTimers> | undefined;
      let root: ReturnType<typeof createRoot> | undefined;
      try {
        const { HOVER_SUBMENU_CLOSE_GRACE_MS, useHoverSubmenu } = await importWithDom(
          () => import("../src/ui/useHoverSubmenu"),
        );
        root = createRoot(dom.window.document.getElementById("root")!);
        timers = installFakeTimers(dom.window);
        const partial = Math.floor(HOVER_SUBMENU_CLOSE_GRACE_MS / 2);
        let api: ReturnType<typeof useHoverSubmenu> | undefined;
        function Probe() {
          api = useHoverSubmenu({ graceMs: HOVER_SUBMENU_CLOSE_GRACE_MS });
          return null;
        }

        await act(async () => {
          root!.render(<Probe />);
        });
        await act(async () => {
          api?.onMouseEnter();
        });
        expect(api?.open).toBe(true);

        await act(async () => {
          api?.onMouseLeave({ buttons: 0 });
        });
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(HOVER_SUBMENU_CLOSE_GRACE_MS);

        await act(async () => {
          vis.setHidden(true);
        });
        expect(timers.active().length).toBe(0);

        timers.advance(partial);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(api?.open).toBe(true);
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(HOVER_SUBMENU_CLOSE_GRACE_MS - partial);

        await act(async () => {
          vis.setHidden(true);
        });
        timers.advance(HOVER_SUBMENU_CLOSE_GRACE_MS);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(api?.open).toBe(false);
        expect(timers.active().length).toBe(0);
        expect(vis.counts().added).toBeGreaterThan(0);
        expect(vis.counts().added).toBe(vis.counts().removed);

        await act(async () => {
          root!.unmount();
        });
        expect(vis.counts().added).toBe(vis.counts().removed);
      } finally {
        if (root) {
          await act(async () => {
            root!.unmount();
          });
        }
        timers?.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "projectSuffix and saidReveal preserve exact parity including \\v and \\f whitespace",
    async () => {
      const suffix = await importWithDom(() => import("../src/agent-session/acpmux/projectSuffix"));
      const said = await importWithDom(() => import("../src/agent-session/acpmux/conversation/saidReveal"));

      // projectSuffix
      const map = suffix.projectSuffixes([
        { cwd: "/Users/leo/wt/lane-a/cmux/", label: "cmux" },
        { cwd: "/Users/leo/wt/lane-b/cmux", label: "cmux" },
        { cwd: "/Users/leo/unique", label: "unique" },
      ]);
      expect(map.get("/Users/leo/wt/lane-a/cmux/")).toBe("lane-a");
      expect(map.get("/Users/leo/wt/lane-b/cmux")).toBe("lane-b");
      expect(map.has("/Users/leo/unique")).toBe(false);

      // saidReveal including Greek final sigma folding and ASCII \v / \f whitespace
      const rev = said.revealedSaid("said:answer:  Οδυσσεύς\vοδυσσεύς\fworld\t\n\r ");
      expect(rev).toEqual({ answer: true, words: ["οδυσσεύσ", "world"] });
      const rows = [
        { id: "r1", kind: "assistant", text: "only world here" },
        { id: "r2", kind: "assistant", text: "Οδυσσεύς in the world" },
        { id: "r3", kind: "user", text: "Οδυσσεύς in the world" },
      ] as unknown as Parameters<typeof said.saidRows>[0];
      expect(said.saidRows(rows, rev!)).toEqual(["r2"]);
    },
    { timeout: 15_000 },
  );
});
