// l10n-allow-file: test fixtures and assertions, not shipped UI.
import { describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { StartingSend } from "../src/agent-session/acpmux/startingSends";
import type { SubagentLimitController } from "../src/agent-session/acpmux/session-info/subagentLimitStepperModel";
import type { AccountsState } from "../src/pages/settings/ops";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "HTMLInputElement",
  "Event",
  "KeyboardEvent",
  "MouseEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

type FakeTimer = {
  id: number;
  fn: () => void;
  delay: number;
  at: number;
  cleared: boolean;
};

function installDomEnv() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
  });
  const scope = globalThis as Record<string, unknown>;
  const saved: Array<[string, boolean, unknown]> = DOM_KEYS.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    HTMLInputElement: dom.window.HTMLInputElement,
    Event: dom.window.Event,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: () => 0,
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return { dom, saved, container: dom.window.document.getElementById("root")! };
}

function installFakeClock(win: Window) {
  let now = 3_000_000;
  let nextId = 1;
  const timers = new Map<number, FakeTimer>();
  const origDateNow = Date.now;
  const origGlobalSet = globalThis.setTimeout;
  const origGlobalClear = globalThis.clearTimeout;
  const origWinSet = win.setTimeout;
  const origWinClear = win.clearTimeout;

  const fakeSet = ((fn: TimerHandler, delay?: number) => {
    const id = nextId++;
    const ms = Math.max(0, Number(delay ?? 0));
    timers.set(id, {
      id,
      fn: typeof fn === "function" ? (fn as () => void) : () => {},
      delay: ms,
      at: now + ms,
      cleared: false,
    });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as unknown as typeof setTimeout;

  const fakeClear = ((id?: ReturnType<typeof setTimeout> | number) => {
    if (typeof id === "number") {
      const entry = timers.get(id);
      if (entry) {
        entry.cleared = true;
        timers.delete(id);
      }
    }
  }) as typeof clearTimeout;

  Date.now = () => now;
  globalThis.setTimeout = fakeSet;
  globalThis.clearTimeout = fakeClear;
  win.setTimeout = fakeSet as unknown as typeof win.setTimeout;
  win.clearTimeout = fakeClear as unknown as typeof win.clearTimeout;

  const active = () => Array.from(timers.values()).filter((t) => !t.cleared);

  return {
    now: () => now,
    active,
    advance(ms: number) {
      const target = now + ms;
      while (true) {
        let next: FakeTimer | undefined;
        for (const t of timers.values()) {
          if (!t.cleared && t.at <= target && (!next || t.at < next.at || (t.at === next.at && t.id < next.id))) {
            next = t;
          }
        }
        if (!next) break;
        now = next.at;
        timers.delete(next.id);
        next.fn();
      }
      now = target;
    },
    jump(ms: number) {
      now += ms;
    },
    fireNextEarly(earlyMs: number) {
      let next: FakeTimer | undefined;
      for (const t of timers.values()) {
        if (!t.cleared && (!next || t.at < next.at || (t.at === next.at && t.id < next.id))) {
          next = t;
        }
      }
      if (!next) return false;
      now = Math.max(now, next.at - earlyMs);
      timers.delete(next.id);
      next.fn();
      return true;
    },
    restore() {
      Date.now = origDateNow;
      globalThis.setTimeout = origGlobalSet;
      globalThis.clearTimeout = origGlobalClear;
      win.setTimeout = origWinSet;
      win.clearTimeout = origWinClear;
      timers.clear();
    },
  };
}

function trackVisibility(doc: Document) {
  let added = 0;
  let removed = 0;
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

  let hidden = false;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });

  return {
    setHidden(next: boolean) {
      hidden = next;
      if (next) doc.documentElement.setAttribute("data-cmux-page-hidden", "1");
      else doc.documentElement.removeAttribute("data-cmux-page-hidden");
      doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
    },
    counts: () => ({ added, removed, active: added - removed }),
    restore() {
      doc.addEventListener = origAdd;
      doc.removeEventListener = origRemove;
    },
  };
}

async function flushMicrotasks(count = 8) {
  for (let i = 0; i < count; i += 1) {
    await Promise.resolve();
  }
}

describe("Wave 4S parked-tab timer hibernation & coalescing", () => {
  test(
    "useLasting & useConnectionQuietFrom hibernate while hidden and unsubscribe immediately on expiry",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const { useLasting, useConnectionQuietFrom } = await importWithDom(() => import("../src/ui/lasting"));
        let lastingOut = false;
        let quietOut = false;
        function Probe({ active }: { active: boolean }) {
          lastingOut = useLasting(active, 5_000);
          quietOut = useConnectionQuietFrom(active, undefined, () => clock.now(), 3_000);
          return <div data-lasting={String(lastingOut)} data-quiet={String(quietOut)} />;
        }
        await act(async () => {
          root.render(<Probe active={true} />);
        });
        expect(lastingOut).toBe(false);
        expect(quietOut).toBe(false);
        expect(
          clock
            .active()
            .map((t) => t.delay)
            .sort((a, b) => a - b),
        ).toEqual([3_000, 5_000]);
        expect(vis.counts().active).toBe(1);

        // Hide at t+1000ms -> both timers cleared (0 wakeups while parked)
        clock.advance(1_000);
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);

        // Jump +2500ms (t+3500ms: quietOut is overdue, lastingOut has 1500ms left)
        clock.jump(2_500);
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(quietOut).toBe(true);
        expect(lastingOut).toBe(false);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(1_500);

        // Advance remaining 1500ms -> lastingOut fires and removes visibility listener before unmount
        await act(async () => {
          clock.advance(1_500);
          await flushMicrotasks();
        });
        expect(lastingOut).toBe(true);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useAnswerHold & useAnswerHoldSet coalesce N entries onto 1 timer, hibernate while hidden, and unsubscribe",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const { useAnswerHold, useAnswerHoldSet } = await importWithDom(
          () => import("../src/agent-session/acpmux/answerHold"),
        );
        let holdVal: string | undefined;
        let setHold!: (v: string | undefined) => void;
        let holdSet!: { held: ReadonlySet<string>; add(id: string): void; remove(id: string): void };
        const released: string[] = [];
        function Probe() {
          const [v, s] = useAnswerHold<string>(4_000, (val) => released.push(val));
          holdVal = v;
          setHold = s;
          holdSet = useAnswerHoldSet(5_000);
          return <div data-count={holdSet.held.size} />;
        }
        await act(async () => {
          root.render(<Probe />);
        });
        expect(clock.active()).toHaveLength(0);

        // Add 3 items at t=0, t=1000, t=2000 -> STILL ONLY 1 coalesced timer for useAnswerHoldSet!
        await act(async () => {
          holdSet.add("a");
        });
        clock.advance(1_000);
        await act(async () => {
          holdSet.add("b");
        });
        clock.advance(1_000);
        await act(async () => {
          holdSet.add("c");
          setHold("retry-1");
        });
        expect(holdSet.held.size).toBe(3);
        expect(holdVal).toBe("retry-1");
        // 1 timer for holdSet (soonest "a" in 3000ms) + 1 timer for holdVal (4000ms) = 2 total (not 4!)
        expect(
          clock
            .active()
            .map((t) => t.delay)
            .sort((a, b) => a - b),
        ).toEqual([3_000, 4_000]);

        // Hide -> 0 timers while parked; jump past all expiries -> restore drops all & unsubscribes
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(10_000);
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(holdSet.held.size).toBe(0);
        expect(holdVal).toBeUndefined();
        expect(released).toEqual(["retry-1"]);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useTurnHandover, useSubagentLimitController, and useTrayLinger hibernate while hidden",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const [{ useTurnHandover, HANDOVER_MS }, { useSubagentLimitController }, { useTrayLinger }] =
          await importWithDom(() =>
            Promise.all([
              import("../src/agent-session/acpmux/composer/turnHandover"),
              import("../src/agent-session/acpmux/session-info/subagentLimitStepperModel"),
              import("../src/agent-session/acpmux/subagents/trayLinger"),
            ]),
          );
        let handing = false;
        let ctrl!: SubagentLimitController;
        let keptSize = 0;
        const queue = [{ id: "q1", prompt: "next" }];
        function Probe({ working, ended }: { working: boolean; ended: Array<{ key: string; endedAt?: number }> }) {
          handing = useTurnHandover(working, queue, false);
          ctrl = useSubagentLimitController({
            chatId: "chat-1",
            limits: { maxRunning: 2 },
            onSet: async () => {
              throw new Error("denied");
            },
          });
          const lingered = useTrayLinger("chat-1", [], ended, false, {
            grace: 3_000,
            cooldown: 0,
            together: 0,
            clock: () => clock.now(),
          });
          keptSize = lingered.kept.size;
          return <div data-handing={String(handing)} />;
        }
        await act(async () => {
          root.render(<Probe working={true} ended={[]} />);
        });
        // End turn -> starts HANDOVER_MS timer; trigger refused limit -> starts 4000ms timer; add ended tray item -> 3000ms
        await act(async () => {
          root.render(<Probe working={false} ended={[{ key: "cmd:1", endedAt: clock.now() }]} />);
        });
        await act(async () => {
          ctrl.set(3);
          await flushMicrotasks();
        });
        expect(handing).toBe(true);
        expect(ctrl.state).toBe("failed");
        expect(keptSize).toBe(1);
        expect(
          clock
            .active()
            .map((t) => t.delay)
            .sort((a, b) => a - b),
        ).toEqual([HANDOVER_MS, 3_000, 4_000]);

        // Hide -> all 3 timers cancelled
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(5_000);

        // Restore after all 3 deadlines -> all expire immediately and drop visibility listener before unmount
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(handing).toBe(false);
        expect(ctrl.state).toBeUndefined();
        expect(keptSize).toBe(0);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useLiveReconnectingLabel hibernates its link-down deadline while hidden and unsubscribes immediately on expiry",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const { LIVE_LINK_DEADLINE_MS, useLiveReconnectingLabel } = await importWithDom(
          () => import("../src/agent-session/acpmux/conversation/reconnectingLine"),
        );
        let shown: ReturnType<typeof useLiveReconnectingLabel> | undefined;
        const t = (key: string) => key;
        const startedAt = clock.now();
        function Probe() {
          shown = useLiveReconnectingLabel(
            {
              isWorking: true,
              connection: "disconnected",
              chatAttached: false,
              tailMidTurn: false,
              daemonWaitingSince: startedAt,
              cloudAsleep: false,
              linkDown: false,
              machineLink: null,
              machineName: "cloud-1",
            },
            t as never,
          );
          return <div data-failed={String(Boolean(shown?.progress?.failed))} />;
        }

        await act(async () => {
          root.render(<Probe />);
        });
        expect(clock.active().some((rec) => rec.delay === LIVE_LINK_DEADLINE_MS)).toBe(true);
        expect(vis.counts().active).toBe(1);

        // Hide at t+1000ms -> usePast deadline timer must be cleared (0 wakeups while parked)
        clock.advance(1_000);
        vis.setHidden(true);
        expect(clock.active().some((rec) => rec.delay >= LIVE_LINK_DEADLINE_MS - 1_000)).toBe(false);

        // Jump past LIVE_LINK_DEADLINE_MS and restore -> fails immediately and unsubscribes before unmount
        clock.jump(LIVE_LINK_DEADLINE_MS + 1_000);
        await act(async () => {
          vis.setHidden(false);
          clock.advance(0);
          await flushMicrotasks();
        });
        expect(shown?.progress?.failed).toBe(true);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useAnswerHoldSet and useConnectionQuietFrom re-arm cleanly when setTimeout wakes 1ms early",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const [{ useAnswerHoldSet }, { useConnectionQuietFrom }] = await importWithDom(() =>
          Promise.all([import("../src/agent-session/acpmux/answerHold"), import("../src/ui/lasting")]),
        );
        let holdSet!: { held: ReadonlySet<string>; add(id: string): void; remove(id: string): void };
        let quietOut = false;
        function Probe({ quietActive }: { quietActive: boolean }) {
          holdSet = useAnswerHoldSet(5_000);
          quietOut = useConnectionQuietFrom(quietActive, undefined, () => clock.now(), 3_000);
          return <div data-count={holdSet.held.size} data-quiet={String(quietOut)} />;
        }

        // First exercise useConnectionQuietFrom 1ms early wake
        await act(async () => {
          root.render(<Probe quietActive={true} />);
        });
        expect(quietOut).toBe(false);
        expect(clock.active().map((t) => t.delay)).toEqual([3_000]);
        expect(vis.counts().active).toBe(1);

        await act(async () => {
          expect(clock.fireNextEarly(1)).toBe(true);
          await flushMicrotasks();
        });
        expect(quietOut).toBe(false);
        expect(clock.active().map((t) => t.delay)).toEqual([1]);
        expect(vis.counts().active).toBe(1);

        await act(async () => {
          clock.advance(1);
          await flushMicrotasks();
        });
        expect(quietOut).toBe(true);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);

        // Next exercise useAnswerHoldSet 1ms early wake
        await act(async () => {
          holdSet.add("ask-1");
        });
        expect(holdSet.held.has("ask-1")).toBe(true);
        expect(clock.active().map((t) => t.delay)).toEqual([5_000]);
        expect(vis.counts().active).toBe(1);

        await act(async () => {
          expect(clock.fireNextEarly(1)).toBe(true);
          await flushMicrotasks();
        });
        expect(holdSet.held.has("ask-1")).toBe(true);
        expect(clock.active().map((t) => t.delay)).toEqual([1]);
        expect(vis.counts().active).toBe(1);

        await act(async () => {
          clock.advance(1);
          await flushMicrotasks();
        });
        expect(holdSet.held.size).toBe(0);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Wave 4S hot-path allocation & O(N^2) cuts", () => {
  test(
    "startingSends, PendingAsks.withLeaving, harnessModes, extensionSettings, and allConnectionRows",
    async () => {
      const [
        { withStartingPrompt, withWakingPrompts, startingIn, queuedStartingSends },
        { withLeaving },
        { harnessFamilyMenu, shownModes },
        { readExtensionSettings },
        { allConnectionRows },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/startingSends"),
          import("../src/agent-session/acpmux/conversation/PendingAsks"),
          import("../src/agent-session/acpmux/harnessModes"),
          import("../src/pages/settings/extensionSettings"),
          import("../src/pages/settings/components/AllConnections"),
        ]),
      );

      const sendA: StartingSend = {
        id: "p1",
        text: "hello",
        attachments: [],
        at: 100,
        sentIn: { chat: "c1", visit: 1 },
        asSent: true,
      };
      const sendB: StartingSend = {
        id: "p2",
        text: "world",
        attachments: [],
        at: 200,
        sentIn: { chat: "c1", visit: 1 },
        asSent: true,
      };
      const snap = { rows: [{ id: "local-p1", kind: "user", text: "hello", at: 100 }] } as unknown as AcpmuxSnapshot;
      const withSent = withStartingPrompt(snap, [sendA, sendB]);
      expect(withSent.rows.map((r) => r.id)).toEqual(["local-p1", "local-p2"]);
      expect(withWakingPrompts(snap, [sendA, sendB]).rows.map((r) => r.id)).toEqual(["local-p1", "local-p2"]);
      expect(queuedStartingSends([sendA, sendB], snap.rows).map((s) => s.id)).toEqual(["p2"]);
      // startingIn fast-path returns exact same array reference when all match
      const list = [sendA, sendB];
      expect(startingIn(list, { chat: "c1", visit: 1 }, undefined)).toBe(list);

      // PendingAsks.withLeaving O(N) dedup preserves order and marks leaving keys
      const r1 = {
        id: "a1",
        at: 1,
        kind: "agent",
        text: "q1",
        nextStep: { ask: { question: "q1" } },
      } as unknown as AcpmuxRow;
      const r2 = {
        id: "a2",
        at: 2,
        kind: "agent",
        text: "q2",
        nextStep: { ask: { question: "q2" } },
      } as unknown as AcpmuxRow;
      const r3 = {
        id: "a3",
        at: 3,
        kind: "agent",
        text: "q3",
        nextStep: { ask: { question: "q3" } },
      } as unknown as AcpmuxRow;
      const res = withLeaving([r1, r2], [r2, r3]);
      expect(res.asks.map((r) => r.id)).toEqual(["a1", "a2", "a3"]);
      expect([...res.leaving]).toEqual(["1\u0000q1"]);

      // harnessModes.shownModes preserves family order + custom modes without extra maps/arrays
      const claudeMenu = harnessFamilyMenu("claude", "claude");
      const modes = shownModes(
        claudeMenu,
        [
          { id: "plan", name: "Plan" },
          { id: "auto", name: "Auto" },
          { id: "custom-mode", name: "Custom" },
        ],
        undefined,
      );
      expect(modes.map((m) => m.id)).toEqual(["auto", "plan", "custom-mode"]);

      // readExtensionSettings direct loops without flatMap
      const ext = readExtensionSettings({
        apps: [
          {
            app: "demo-ext",
            name: "Demo Extension",
            enabled: true,
            schema: {
              properties: {
                flag: { type: "boolean", title: "Enable flag", default: true },
                bad: { type: "object" },
              },
            },
            values: { flag: false },
          },
          { app: "empty-ext", schema: { properties: {} } },
        ],
      });
      expect(ext).toHaveLength(1);
      expect(ext[0]!.settings.map((s) => s.key)).toEqual(["flag"]);

      // allConnectionRows deduplicates GitHub accounts & joins details without intermediate arrays
      const accounts: AccountsState = {
        cmux: { title: "cmux", name: "Alice", detail: "Pro", statusKind: "success", status: "Signed in" },
        github: { connections: [{ account: "alice-dev" }, { account: "octo" }] },
        signInAccounts: [
          { id: "gh1", family: "github", name: "alice-dev", signedIn: true },
          { id: "cl1", family: "claude", name: "Work", email: "alice@example.com", signedIn: true },
        ],
        groups: [],
      } as unknown as AccountsState;
      const connRows = allConnectionRows(accounts, [], null, 1_000);
      expect(connRows.find((r) => r.id === "cmux")?.detail).toBe("Alice · Pro");
      expect(connRows.find((r) => r.id === "github")?.detail).toBe("alice-dev, octo");
      expect(connRows.find((r) => r.id === "signin:claude:cl1")?.detail).toBe("Work · alice@example.com");
    },
    { timeout: 15_000 },
  );
});
