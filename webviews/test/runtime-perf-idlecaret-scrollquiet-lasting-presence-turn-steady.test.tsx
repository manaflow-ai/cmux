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
    return origRemove(type, listener, opts as EventListenerOptions);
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
  let now = 10_000;
  let nextId = 1;
  const records: TimerRecord[] = [];
  const origSet = globalThis.setTimeout;
  const origClear = globalThis.clearTimeout;
  const origDateNow = Date.now;
  const origWinSet = win?.setTimeout;
  const origWinClear = win?.clearTimeout;

  const setFn = ((fn: (...args: unknown[]) => void, delay = 0) => {
    const rec: TimerRecord = { id: nextId++, delay: Number(delay), cleared: false, fn: () => fn() };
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
      last.cleared = true;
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

describe("Wave 4M: parked-tab hibernation & hot-path allocation cuts", () => {
  test("idleCaret coalesces keystroke timers and hibernates while parked", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const timers = installFakeTimers(dom.window);
    try {
      const { CARET_STILL_CLASS, caretStill, stillCaretWhenIdle } = await importWithDom(
        () => import("../src/agent-session/acpmux/idleCaret"),
      );
      const savedMs = caretStill.ms;
      caretStill.ms = 1_000;
      try {
        const stop = stillCaretWhenIdle(dom.window.document);
        expect(timers.records.length).toBe(1);
        expect(timers.records[0]!.delay).toBe(1_000);
        // 20 rapid keystrokes within the window arm zero additional timers (trailing deadline).
        for (let i = 0; i < 20; i += 1) {
          timers.advance(20);
          dom.window.document.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "a" }));
        }
        expect(timers.records.length).toBe(1);
        expect(dom.window.document.documentElement.classList.contains(CARET_STILL_CLASS)).toBe(false);

        // Hiding parks the timer immediately and stills the caret.
        vis.setHidden(true);
        expect(timers.active().length).toBe(0);
        expect(dom.window.document.documentElement.classList.contains(CARET_STILL_CLASS)).toBe(true);

        // Restoring visibility un-stills and re-arms once.
        vis.setHidden(false);
        expect(dom.window.document.documentElement.classList.contains(CARET_STILL_CLASS)).toBe(false);
        expect(timers.active().length).toBe(1);

        stop();
        expect(timers.active().length).toBe(0);
        expect(vis.counts().added).toBe(vis.counts().removed);
      } finally {
        caretStill.ms = savedMs;
      }
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("scrollQuiet hibernates its timer while hidden and catches up on visibility restore", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    let now = 5_000;
    let nextId = 1;
    const active = new Map<number, () => void>();
    const clock = {
      now: () => now,
      set: (fn: () => void, _ms: number) => {
        const id = nextId++;
        active.set(id, fn);
        return id;
      },
      clear: (id: unknown) => {
        active.delete(id as number);
      },
    };
    try {
      const { createScrollQuiet, SCROLL_QUIET_MS } = await importWithDom(
        () => import("../src/agent-session/acpmux/scrollQuiet"),
      );
      const sq = createScrollQuiet(clock, undefined, dom.window.document);
      // Lazy subscription: no visibility listener while waits is empty.
      sq.scrolled();
      expect(vis.counts().added).toBe(0);

      let ran = 0;
      sq.afterScroll(() => {
        ran += 1;
      });
      expect(active.size).toBe(1);
      expect(vis.counts().added).toBe(1);
      expect(vis.counts().removed).toBe(0);

      // Hide mid-wait: clears timer, zero wakeups while parked.
      vis.setHidden(true);
      expect(active.size).toBe(0);
      expect(ran).toBe(0);

      // Advance past quiet period and restore visibility -> runs immediately and detaches visibility listener.
      now += SCROLL_QUIET_MS + 10;
      vis.setHidden(false);
      expect(ran).toBe(1);
      expect(active.size).toBe(0);
      expect(vis.counts().added).toBe(vis.counts().removed);

      // Cancelling the sole wait also detaches the visibility listener immediately.
      sq.scrolled();
      const cancel = sq.afterScroll(() => {
        ran += 1;
      });
      expect(vis.counts().added).toBe(2);
      expect(vis.counts().removed).toBe(1);
      cancel();
      expect(active.size).toBe(0);
      expect(vis.counts().added).toBe(vis.counts().removed);

      sq.dispose();
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useLasting, useConnectionQuietKeys, and useConnectionQuietFrom hibernate while hidden", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    let timers: ReturnType<typeof installFakeTimers> | undefined;
    let resetSwitches: (() => void) | undefined;
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const [
        { CONNECTION_QUIET_MS, QUIET_CONNECT_SWITCH, useLasting, useConnectionQuietFrom, useConnectionQuietKeys },
        { setExperimentSwitches },
      ] = await importWithDom(() => Promise.all([import("../src/ui/lasting"), import("../src/experiments/switches")]));
      setExperimentSwitches({ [QUIET_CONNECT_SWITCH]: true });
      resetSwitches = () => setExperimentSwitches({});
      timers = installFakeTimers(dom.window);
      let lastingVal = false;
      let quietFromVal = false;
      let quietKeyVal = false;
      function Harness({ active }: { active: boolean }) {
        lastingVal = useLasting(active, 500);
        quietFromVal = useConnectionQuietFrom(active, 10_000, () => timers!.now(), 500);
        const quietKeys = useConnectionQuietKeys(() => timers!.now());
        quietKeyVal = quietKeys("row-1", active);
        return null;
      }

      vis.setHidden(true);
      await act(async () => {
        root.render(<Harness active />);
      });
      expect(lastingVal).toBe(false);
      expect(quietFromVal).toBe(false);
      expect(quietKeyVal).toBe(false);
      expect(timers.active().length).toBe(0);

      // Visible before deadlines -> arms remaining time for all 3 hooks.
      timers.advance(200);
      await act(async () => {
        vis.setHidden(false);
      });
      expect(timers.active().length).toBe(3);
      expect(
        timers
          .active()
          .map((t) => t.delay)
          .sort((a, b) => a - b),
      ).toEqual([300, 300, CONNECTION_QUIET_MS - 200]);

      // Hide again, pass all deadlines, restore -> all 3 flip true immediately.
      await act(async () => {
        vis.setHidden(true);
      });
      expect(timers.active().length).toBe(0);
      timers.advance(CONNECTION_QUIET_MS);
      await act(async () => {
        vis.setHidden(false);
      });
      expect(lastingVal).toBe(true);
      expect(quietFromVal).toBe(true);
      expect(quietKeyVal).toBe(true);
      expect(timers.active().length).toBe(0);
      // Completed one-shot hooks unsubscribe immediately without waiting for unmount.
      expect(vis.counts().added).toBeGreaterThan(0);
      expect(vis.counts().added).toBe(vis.counts().removed);

      await act(async () => {
        root.unmount();
      });
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      resetSwitches?.();
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("reconnectingLine usePast hibernates link-down deadline while hidden", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    let timers: ReturnType<typeof installFakeTimers> | undefined;
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const { LIVE_LINK_DEADLINE_MS, useLiveReconnectingLabel } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/reconnectingLine"),
      );
      timers = installFakeTimers(dom.window);
      let shown: ReturnType<typeof useLiveReconnectingLabel> | undefined;
      const t = (key: string) => key;
      function Harness() {
        shown = useLiveReconnectingLabel(
          {
            isWorking: true,
            connection: "disconnected",
            chatAttached: false,
            tailMidTurn: false,
            daemonWaitingSince: 10_000,
            cloudAsleep: false,
            linkDown: false,
            machineLink: null,
            machineName: "cloud-1",
          },
          t as never,
        );
        return null;
      }

      vis.setHidden(true);
      await act(async () => {
        root.render(<Harness />);
      });
      // usePast must not arm its LIVE_LINK_DEADLINE_MS timer while hidden.
      expect(timers.active().some((rec) => rec.delay >= LIVE_LINK_DEADLINE_MS)).toBe(false);

      // Fire any non-hibernated outer grace timers, advance past LIVE_LINK_DEADLINE_MS, and restore visibility.
      timers.advance(LIVE_LINK_DEADLINE_MS + 1_000);
      await act(async () => {
        while (timers!.active().length > 0) timers!.fireLast();
        vis.setHidden(false);
      });
      expect(shown?.progress?.failed).toBe(true);
      expect(timers.active().length).toBe(0);
      // Completed usePast unsubscribes immediately without waiting for unmount.
      expect(vis.counts().added).toBeGreaterThan(0);
      expect(vis.counts().added).toBe(vis.counts().removed);

      await act(async () => {
        root.unmount();
      });
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      timers?.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("turnPresence, turnHandover, useDwell, and useDelayedVisible hibernate timers when parked", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const timers = installFakeTimers(dom.window);
    const origPerfNow = performance.now.bind(performance);
    performance.now = () => timers.now();
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const { useStopPresence, LINGER_MS } = await importWithDom(
        () => import("../src/agent-session/acpmux/composer/turnPresence"),
      );
      const { useTurnHandover, runsNext, HANDOVER_MS } = await importWithDom(
        () => import("../src/agent-session/acpmux/composer/turnHandover"),
      );
      const { useDwell } = await importWithDom(() => import("../src/agent-session/acpmux/subagents/useDwell"));
      const { useDelayedVisible } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/useDelayedVisible"),
      );

      expect(runsNext([{ id: "q1", text: "hi" } as never], false)).toBe(true);
      expect(runsNext([{ id: "q1", text: "hi", held: true } as never], false)).toBe(false);
      expect(runsNext([{ id: "q1", text: "hi" } as never], true)).toBe(false);

      let stopShown = false;
      let handing = false;
      let dwelt = "";
      let delayed = false;
      const queue = [{ id: "q1", text: "next" }] as never;

      function Harness({ running, label }: { running: boolean; label: string }) {
        stopShown = useStopPresence(running, "s1").shown;
        handing = useTurnHandover(running, queue, false);
        dwelt = useDwell(label, 400);
        delayed = useDelayedVisible(300);
        return null;
      }

      await act(async () => {
        root.render(<Harness running label="a" />);
      });
      expect(stopShown).toBe(true);
      expect(delayed).toBe(false);
      expect(timers.active().length).toBe(1); // useDelayedVisible

      // Hide, then end turn and change dwell label -> 0 active timers while parked.
      await act(async () => {
        vis.setHidden(true);
      });
      expect(timers.active().length).toBe(0);
      await act(async () => {
        root.render(<Harness running={false} label="b" />);
      });
      expect(handing).toBe(true);
      expect(dwelt).toBe("a");
      expect(timers.active().length).toBe(0);

      // Advance past all bounds and restore visibility -> all catch up immediately.
      timers.advance(Math.max(LINGER_MS, HANDOVER_MS) + 100);
      await act(async () => {
        vis.setHidden(false);
      });
      expect(stopShown).toBe(false);
      expect(handing).toBe(false);
      expect(dwelt).toBe("b");
      expect(delayed).toBe(true);
      expect(timers.active().length).toBe(0);
      // Completed useDelayedVisible (and other finished hooks) unsubscribe immediately before unmount.
      expect(vis.counts().added).toBeGreaterThan(0);
      expect(vis.counts().added).toBe(vis.counts().removed);

      await act(async () => {
        root.unmount();
      });
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      performance.now = origPerfNow;
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useSteadyRows, useOwnLog, and useSubagentLimitController hibernate timers when parked", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const timers = installFakeTimers(dom.window);
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const { useSteadyRows } = await importWithDom(() => import("../src/agent-session/acpmux/newtab/useSteadyRows"));
      const { useOwnLog, holdsWholeRun } = await importWithDom(
        () => import("../src/agent-session/acpmux/subagents/subagentOwnLog"),
      );
      const { useSubagentLimitController } = await importWithDom(
        () => import("../src/agent-session/acpmux/session-info/subagentLimitStepperModel"),
      );

      expect(holdsWholeRun("sub1", { rows: [], wholeHistory: true })).toBe(true);

      let steadyOut: readonly { id: string }[] = [];
      let ownCalls = 0;
      let limitCtrl: ReturnType<typeof useSubagentLimitController> | undefined;

      const readOwn = async () => {
        ownCalls += 1;
        if (ownCalls === 1) throw new Error("transient");
        return [];
      };
      const chat = { session: "c1" };
      const keyOf = (row: { id: string }) => row.id;

      function Harness({ rows }: { rows: { id: string }[] }) {
        steadyOut = useSteadyRows(rows, "q", keyOf, undefined);
        useOwnLog("sub1", chat, readOwn, true);
        limitCtrl = useSubagentLimitController({
          chatId: "c1",
          limits: { maxRunning: 2 },
          onSet: () => Promise.reject(new Error("refused")),
        });
        return null;
      }

      vis.setHidden(true);
      await act(async () => {
        root.render(<Harness rows={[{ id: "r1" }, { id: "r2" }]} />);
      });
      // Row r2 goes missing, ownLog failed once, and limit set fails -> all 3 timers stay parked!
      await act(async () => {
        root.render(<Harness rows={[{ id: "r1" }]} />);
        limitCtrl!.set(3);
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(steadyOut.map((r) => r.id)).toEqual(["r1", "r2"]);
      expect(ownCalls).toBe(1);
      expect(limitCtrl!.state).toBe("failed");
      expect(timers.active().length).toBe(0);

      // Advance past all timers and restore -> steady row drops, ownLog retries, refusal clears.
      timers.advance(10_000);
      await act(async () => {
        vis.setHidden(false);
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(steadyOut.map((r) => r.id)).toEqual(["r1"]);
      expect(ownCalls).toBe(2);
      expect(limitCtrl!.state).toBeUndefined();
      expect(timers.active().length).toBe(0);
      // Completed useOwnLog (and other finished hooks) unsubscribe immediately before unmount.
      expect(vis.counts().added).toBeGreaterThan(0);
      expect(vis.counts().added).toBe(vis.counts().removed);

      await act(async () => {
        root.unmount();
      });
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("PresenceClient coalesces keystroke idle timers and matches whitespace parity", async () => {
    const { PresenceClient, TYPING_IDLE_MS } = await importWithDom(
      () => import("../src/agent-session/acpmux/multiplayer/presenceClient"),
    );
    const timers = installFakeTimers();
    try {
      const sent: { sessionId: string; on: boolean }[] = [];
      const client = new PresenceClient(
        (_m, p) => {
          sent.push(p);
        },
        () => {},
        () => "owner",
        () => timers.now(),
      );
      client.attached("s1", { presence: { sessionId: "s1", participants: [] } });
      for (let i = 0; i < 25; i += 1) {
        timers.advance(50);
        client.typed(`hello ${i}`);
      }
      // 25 keystrokes within TYPING_IDLE_MS arm only 1 timer (zero clear+set churn).
      expect(timers.records.length).toBe(1);
      expect(sent).toEqual([{ sessionId: "s1", on: true }]);

      // First wake sees remaining trailing time and re-arms once.
      timers.advance(TYPING_IDLE_MS - 24 * 50);
      timers.fireLast();
      expect(sent.length).toBe(1);
      expect(timers.records.length).toBe(2);

      // Second wake fires stopTyping().
      timers.advance(24 * 50);
      timers.fireLast();
      expect(sent.at(-1)).toEqual({ sessionId: "s1", on: false });

      // Unicode whitespace treated as empty.
      client.typed("hi");
      client.typed("\u00a0\u2003\t\n ");
      expect(sent.at(-1)).toEqual({ sessionId: "s1", on: false });
      client.detached();
    } finally {
      timers.restore();
    }
  });

  test("forumRules and ui/presence useArrivals preserve exact parity without intermediate churn", async () => {
    const { forumRules } = await importWithDom(() => import("../src/agent-session/acpmux/rulesNoticeModel"));
    expect(
      forumRules({
        rules: [
          null,
          {
            id: "r1",
            key: "k1",
            body: "b1",
            author: { kind: "person", account: "leo" },
            created: 10,
            acks: [{ sessionId: "s1", at: 20 }, null],
          },
          { id: "r2", key: "k2", body: "b2", author: { kind: "agent", name: "a1" }, acks: "bad" },
          { id: "bad", key: "k3", body: "b3", author: { kind: "other" } },
        ],
      }),
    ).toEqual([
      {
        id: "r1",
        key: "k1",
        body: "b1",
        author: { kind: "person", account: "leo" },
        created: 10,
        acks: [{ sessionId: "s1", at: 20 }],
      },
      {
        id: "r2",
        key: "k2",
        body: "b2",
        author: { kind: "agent", sessionId: "", name: "a1" },
        created: 0,
        acks: [],
      },
    ]);

    const { dom, saved } = setupDom();
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const { useArrivals } = await importWithDom(() => import("../src/ui/presence"));
      const snapshots: ReadonlySet<string>[] = [];
      let markPlayed: ((k: string) => void) | undefined;
      function Harness({ keys, drawn }: { keys: string[]; drawn?: string[] }) {
        const { arrived, played } = useArrivals(keys, drawn);
        snapshots.push(arrived);
        markPlayed = played;
        return null;
      }
      await act(async () => {
        root.render(<Harness keys={["a", "b"]} />);
      });
      // Re-rendering with same keys keeps identical Set reference.
      await act(async () => {
        root.render(<Harness keys={["a", "b"]} />);
      });
      expect(snapshots[0]).toBe(snapshots[1]);
      // Adding c (drawn) and d (not drawn) marks only c arrived.
      await act(async () => {
        root.render(<Harness keys={["a", "b", "c", "d"]} drawn={["a", "b", "c"]} />);
      });
      expect([...snapshots.at(-1)!]).toEqual(["c"]);
      await act(async () => {
        markPlayed!("c");
      });
      expect(snapshots.at(-1)!.size).toBe(0);
      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });
});
