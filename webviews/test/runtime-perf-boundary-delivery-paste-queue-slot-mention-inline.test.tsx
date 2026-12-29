import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import type { PromptDelivery } from "../src/agent-session/acpmux/model";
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

describe("Wave 4N: parked-tab hibernation & hot-path regex/allocation cuts", () => {
  test(
    "PaneBoundary hibernates its 30s stability timer while parked and clears reloads on restore",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      const root = createRoot(dom.window.document.getElementById("root")!);
      const { PaneBoundary } = await importWithDom(() => import("../src/agent-session/acpmux/PaneBoundary"));
      dom.window.sessionStorage.setItem("acpmux.paneReloads", JSON.stringify({ count: 2, since: 10_000 }));
      const timers = installFakeTimers(dom.window);
      try {
        vis.setHidden(true);
        await act(async () => {
          root.render(
            <PaneBoundary>
              <div>ok</div>
            </PaneBoundary>,
          );
        });
        expect(timers.active().length).toBe(0);
        expect(dom.window.sessionStorage.getItem("acpmux.paneReloads")).not.toBeNull();

        // Restoring before 30s arms exact remaining time; hiding clears again.
        timers.advance(10_000);
        vis.setHidden(false);
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(20_000);
        vis.setHidden(true);
        expect(timers.active().length).toBe(0);

        // Past 30s on restore clears reloads immediately and drops visibility subscription.
        timers.advance(25_000);
        vis.setHidden(false);
        expect(dom.window.sessionStorage.getItem("acpmux.paneReloads")).toBeNull();
        expect(timers.active().filter((rec) => rec.delay > 0).length).toBe(0);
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
    },
    { timeout: 15_000 },
  );

  test(
    "usePendingShown, PasteLoadingMark, and useListOpenHold hibernate timers while hidden",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      const timers = installFakeTimers(dom.window);
      const root = createRoot(dom.window.document.getElementById("root")!);
      try {
        const { usePendingShown } = await importWithDom(
          () => import("../src/agent-session/acpmux/conversation/promptDeliveryModel"),
        );
        const { PasteLoadingMark } = await importWithDom(
          () => import("../src/agent-session/acpmux/composer/pasteLoading"),
        );
        const { useListOpenHold } = await importWithDom(
          () => import("../src/agent-session/acpmux/list/useListOpenHold"),
        );

        let pendingShown = false;
        let held = false;
        const delivery: PromptDelivery = {
          promptId: "p1",
          sessionId: "sess-1",
          state: "sending",
          sentAt: timers.now(),
        };
        function Harness() {
          const scroller = useRef<HTMLDivElement>(null);
          pendingShown = usePendingShown(delivery, false);
          const openHold = useListOpenHold(scroller, "sess-1");
          openHold.settle({
            sessionId: "sess-1",
            rowCount: 1,
            viewHeight: 600,
            rowsHeight: 120,
            olderTurnsToLoad: true,
            knownUnloaded: undefined,
            working: false,
          });
          held = openHold.held;
          return (
            <div ref={scroller}>
              <PasteLoadingMark look="glass-bar" upload={null} size={14} />
            </div>
          );
        }

        vis.setHidden(true);
        await act(async () => {
          root.render(<Harness />);
        });
        expect(pendingShown).toBe(false);
        expect(held).toBe(true);
        expect(dom.window.document.querySelector("[data-late]")).toBeNull();
        expect(timers.active().length).toBe(0);

        // Advance past all 3 delays and restore visibility -> all catch up immediately.
        timers.advance(5_000);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(pendingShown).toBe(true);
        expect(held).toBe(false);
        expect(dom.window.document.querySelector("[data-late]")).not.toBeNull();
        expect(timers.active().length).toBe(0);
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
    },
    { timeout: 15_000 },
  );

  test(
    "MoveProgress, useQueue, NewTabAppSlot, and useMentionSearch hibernate timers while parked",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      const timers = installFakeTimers(dom.window);
      const root = createRoot(dom.window.document.getElementById("root")!);
      try {
        const { MoveProgress } = await importWithDom(() => import("../src/agent-session/acpmux/place/MoveProgress"));
        const { useQueue } = await importWithDom(() => import("../src/agent-session/acpmux/queue/useQueue"));
        const { NewTabAppSlot } = await importWithDom(() => import("../src/agent-session/acpmux/newtab/NewTabAppSlot"));
        const { useMentionSearch } = await importWithDom(() => import("../src/agent-session/acpmux/mentionMenuModel"));

        let queueLoads = 0;
        let mentionLoads = 0;
        const unavailable: string[] = [];
        const loadQueue = async () => {
          queueLoads += 1;
          return { items: [] };
        };
        const searchMention = async () => {
          mentionLoads += 1;
          return { results: [] };
        };
        const fakeClient = {
          call: () => new Promise(() => {}),
          onEvent: () => () => {},
          onStatus: () => () => {},
          getStatus: () => ({ state: "connecting" as const }),
        };
        const move = {
          session: "sess-1",
          state: "live" as const,
          direction: "toCloud" as const,
          trigger: "person" as const,
          from: "This Mac",
          to: "cloud-1",
          step: "release" as const,
          stepIndex: 7,
          stepCount: 8,
          startedMs: 10_000,
          elapsedMs: 1_000,
          budgetMs: 10_000,
          overBudget: false,
          finishing: false,
          runsAt: "cloud" as const,
          interruptsTurn: false,
          carries: [],
          canCancel: false,
          canRetry: false,
        };

        function Harness({ refreshKey, query }: { refreshKey: string; query: string }) {
          useQueue(loadQueue, refreshKey);
          useMentionSearch(searchMention, query);
          return (
            <>
              <MoveProgress move={move} onCancel={() => {}} onRetry={() => {}} now={20_000} linger={2_500} />
              <NewTabAppSlot
                app="demo"
                client={fakeClient as never}
                deadlineMs={2_000}
                onUnavailable={(r) => unavailable.push(r)}
              />
            </>
          );
        }

        vis.setHidden(true);
        await act(async () => {
          root.render(<Harness refreshKey="k1" query="abc" />);
        });
        // Initial queue load ran synchronously on mount; subsequent refreshKey change while hidden stays parked.
        expect(queueLoads).toBe(1);
        await act(async () => {
          root.render(<Harness refreshKey="k2" query="abcd" />);
        });
        expect(queueLoads).toBe(1);
        expect(mentionLoads).toBe(0);
        expect(unavailable.length).toBe(0);
        expect(dom.window.document.querySelector(".acpmux-move")).not.toBeNull();
        expect(timers.active().length).toBe(0);

        // Restore after all bounds -> MoveProgress dismisses, queue/mention fire, slot times out.
        timers.advance(3_000);
        await act(async () => {
          vis.setHidden(false);
          await Promise.resolve();
          await Promise.resolve();
        });
        expect(queueLoads).toBe(2);
        expect(mentionLoads).toBe(1);
        expect(unavailable.length).toBe(1);
        expect(dom.window.document.querySelector(".acpmux-move")).toBeNull();
        expect(timers.active().length).toBe(0);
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
    },
    { timeout: 15_000 },
  );

  test(
    "ChiefTaskHat hibernates expiry timer while hidden and skips re-arming on unrelated re-renders",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      const { ChiefTaskHat } = await importWithDom(() => import("../src/pages/home-channels/ChiefTaskHat"));
      const { HAT_TTL_MS } = await importWithDom(() => import("../src/pages/home-channels/chiefTasks"));
      const root = createRoot(dom.window.document.getElementById("root")!);
      const timers = installFakeTimers(dom.window);
      try {
        const startedAt = timers.now() - 5_000;
        const endedAt = timers.now();
        const book = {
          subscribe: () => () => {},
          getVersion: () => 1,
          entriesOf: () => [
            {
              run: {
                id: "r1",
                author: "chief",
                conversation: "c1",
                startedAt,
                status: "done",
              },
              steps: [
                {
                  kind: "tool",
                  at: startedAt,
                  tool: {
                    name: "spawn",
                    input: { tasks: ["Title: Check PR"] },
                    output: "- a1: hidden: started",
                    startedAt,
                  },
                },
                {
                  kind: "note",
                  text: "[a1] green",
                  at: endedAt,
                },
              ],
            },
          ],
        } as never;
        const strings = { t: (k: string) => k } as never;

        vis.setHidden(true);
        await act(async () => {
          root.render(<ChiefTaskHat book={book} conversation="c1" strings={strings} look="summary" />);
        });
        expect(dom.window.document.querySelector(".lg-task-hat")).not.toBeNull();
        expect(timers.active().length).toBe(0);

        await act(async () => {
          vis.setHidden(false);
        });
        expect(timers.active().length).toBe(1);
        expect(timers.active()[0]!.delay).toBe(HAT_TTL_MS);
        const armedBefore = timers.records.length;
        // Re-rendering with same tasks must not churn the expiry timer.
        await act(async () => {
          root.render(<ChiefTaskHat book={book} conversation="c1" strings={strings} look="summary" />);
        });
        expect(timers.records.length).toBe(armedBefore);

        // Hide, advance past HAT_TTL_MS, restore -> task expires immediately.
        await act(async () => {
          vis.setHidden(true);
        });
        expect(timers.active().length).toBe(0);
        timers.advance(HAT_TTL_MS + 100);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(dom.window.document.querySelector(".lg-task-hat")).toBeNull();
        expect(timers.active().length).toBe(0);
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
    },
    { timeout: 15_000 },
  );

  test(
    "SentVideoTile Poster hibernates its failed-read retry timer while parked",
    async () => {
      const { dom, saved } = setupDom();
      const vis = installVisibilityStub(dom.window.document);
      const timers = installFakeTimers(dom.window);
      const root = createRoot(dom.window.document.getElementById("root")!);
      try {
        const { SentVideoTile } = await importWithDom(
          () => import("../src/agent-session/acpmux/conversation/SentVideoTile"),
        );
        const { TurnActionsContext } = await importWithDom(
          () => import("../src/agent-session/acpmux/conversation/turnActions"),
        );
        const { attachmentRetry } = await importWithDom(() => import("../src/pages/shared/attachmentRetry"));
        const prevDelays = attachmentRetry.delaysMs;
        attachmentRetry.delaysMs = [];
        let reads = 0;
        const promptImage = async () => {
          reads += 1;
          if (reads === 1) throw new Error("transient");
          return "data:image/jpeg;base64,AAAA";
        };
        try {
          vis.setHidden(true);
          await act(async () => {
            root.render(
              <TurnActionsContext.Provider value={{ promptImage }}>
                <SentVideoTile
                  video={{
                    name: "clip.mov",
                    path: "/tmp/clip.mov",
                    width: 320,
                    height: 180,
                    poster: { id: "vid-poster-w4n", mimeType: "image/jpeg" },
                  }}
                />
              </TurnActionsContext.Provider>,
            );
            for (let i = 0; i < 8; i += 1) await Promise.resolve();
          });
          expect(reads).toBe(1);
          // Failed poster retry backoff (2000ms) must stay hibernated while hidden.
          expect(timers.active().some((rec) => rec.delay === 2_000)).toBe(false);

          // Advance past the 2000ms first backoff and restore -> retries immediately and loads poster.
          timers.advance(2_500);
          await act(async () => {
            vis.setHidden(false);
            await Promise.resolve();
            await Promise.resolve();
          });
          expect(reads).toBe(2);
          expect(vis.counts().added).toBeGreaterThan(0);
          expect(vis.counts().added).toBe(vis.counts().removed);

          await act(async () => {
            root.unmount();
          });
          expect(vis.counts().added).toBe(vis.counts().removed);
        } finally {
          attachmentRetry.delaysMs = prevDelays;
        }
      } finally {
        timers.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "mentionQuery, inlineText, savedPrompts, and trayCommandKinds preserve exact parity",
    async () => {
      const { mentionQuery } = await importWithDom(() => import("../src/agent-session/acpmux/mentionMenuModel"));
      expect(mentionQuery("check @src/app.ts", 17)).toEqual({ start: 6, query: "src/app.ts" });
      expect(mentionQuery("inside `@src/app.ts`", 19)).toBeUndefined();
      expect(mentionQuery("`a` and @src/app.ts", 19)).toEqual({ start: 8, query: "src/app.ts" });

      const { hasMarks, plainText, inlineText } = await importWithDom(
        () => import("../src/agent-session/acpmux/question/inlineText"),
      );
      expect(hasMarks("Plain option label without markup")).toBe(false);
      expect(inlineText("Plain option label without markup")).toBe("Plain option label without markup");
      expect(hasMarks("Use **bold _and_ `code`** with [link](https://x.test)")).toBe(true);
      expect(plainText("Use **bold _and_ `code`** with [link](https://x.test)")).toBe("Use bold and code with link");
      expect(plainText("Escaped \\*star\\* and snake_case_var")).toBe("Escaped *star* and snake_case_var");

      const { fillPrompt, suggestedName } = await importWithDom(
        () => import("../src/agent-session/acpmux/savedPrompts"),
      );
      expect(fillPrompt("Plain prompt with no vars", { cwd: "/a/b" })).toEqual({ text: "Plain prompt with no vars" });
      expect(
        fillPrompt("Hi {{folder}} {{missing}}", {
          cwd: "/Users/dev/cmux/",
          now: new Date(2026, 0, 2, 3, 4),
        }),
      ).toEqual({ text: "Hi cmux {{missing}}", open: [8, 19] });
      expect(suggestedName("/cmd   **One**  two\tthree four five six")).toBe("One two three four five");

      const { commandKind } = await importWithDom(
        () => import("../src/agent-session/acpmux/subagents/trayCommandKinds"),
      );
      expect(commandKind("acpmux send peer hello")).toBe("sends");
      expect(commandKind("bun test foo.test.ts")).toBe("tests");
      expect(commandKind("bun test foo.test.ts")).toBe("tests"); // cached hit
      expect(commandKind("cargo build --release")).toBe("builds");
      expect(commandKind("sleep 30")).toBe("waits");
      expect(commandKind("codex review")).toBe("reviews");
      expect(commandKind("echo " + "x".repeat(1200))).toBe("commands"); // >1024 bypasses cache cleanly
    },
    { timeout: 15_000 },
  );
});
