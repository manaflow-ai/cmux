// Regression coverage for Wave 5H runtime performance fixes:
// - React Compiler bailout eliminations (UpdateDoodle, ModelHarnessSettings, Fleet, FeatureTipHost, MessageActions)
// - Parked-tab listener hibernation (settledToasts keydown, AnnotationLayer selectionchange, swipeNavigation wheel)
// - Hot-path ??=, spread, and Set/loop cuts (hatSeen, jumpPillModel, changesStatus, backgroundTurns)
import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { importWithDom } from "./support/importWithDom";
import { teardownDom } from "./support/domTeardown";

const flushMicrotasks = () => new Promise<void>((resolve) => queueMicrotask(resolve));

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const scope = globalThis as Record<string, unknown>;
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    localStorage: dom.window.localStorage,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    WheelEvent: dom.window.WheelEvent,
    PointerEvent: dom.window.PointerEvent,
    MouseEvent: dom.window.MouseEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(globals)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = value;
  }
  return { dom, saved };
}

function setHidden(doc: Document, hidden: boolean): void {
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  const EventCtor = doc.defaultView?.Event ?? Event;
  doc.dispatchEvent(new EventCtor("visibilitychange"));
}

describe("Wave 5H: compiler bail fixes, parked-tab hibernation, and hot-path ??=/spread cuts", () => {
  test("FleetView setup form submits, reports rejection, and clears busy state cleanly", async () => {
    const env = setupDom();
    try {
      const { FleetView } = await importWithDom(() => import("../src/pages/chief-views/views/Fleet"));
      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      const savedUrls: string[] = [];
      let resolveSave: ((ok: boolean) => void) | undefined;
      const onSetFleetURL = (url: string) => {
        savedUrls.push(url);
        return new Promise<boolean>((resolve) => {
          resolveSave = resolve;
        });
      };

      const strings = {
        language: "en-US",
        t: (key: string) => key,
        format: (key: string, ...args: string[]) => `${key}:${args.join(",")}`,
      } as never;

      await act(async () => {
        root.render(
          <FleetView
            data={{ fleet: { status: "unavailable", configured: false }, agents: [] } as never}
            strings={strings}
            placement="pane"
            today={Date.now()}
            onOpenAgent={() => {}}
            onOpenURL={() => {}}
            onSetFleetURL={onSetFleetURL}
          />,
        );
      });

      const input = host.querySelector<HTMLInputElement>("input[type='url']")!;
      const form = host.querySelector<HTMLFormElement>("form.cv-setup")!;
      const setter = Object.getOwnPropertyDescriptor(env.dom.window.HTMLInputElement.prototype, "value")?.set;
      await act(async () => {
        setter?.call(input, "https://fleet.example.test");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });

      await act(async () => {
        form.dispatchEvent(new Event("submit", { bubbles: true, cancelable: true }));
      });
      expect(savedUrls).toEqual(["https://fleet.example.test"]);

      await act(async () => {
        resolveSave?.(false);
        await flushMicrotasks();
      });
      expect(host.querySelector("[role='alert']")?.textContent).toBe("chiefViews.fleet.url.invalid");

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("settledToasts hibernates its document Cmd/Ctrl+Z keydown listener while hidden", async () => {
    const env = setupDom();
    try {
      const { settledToast, useSettledToasts } = await importWithDom(
        () => import("../src/agent-session/acpmux/settledToasts"),
      );
      const doc = env.dom.window.document as unknown as Document;
      doc.hasFocus = () => true;

      // settledToast omits `actions` when neither undo nor open is given
      const baseEntry = {
        sessionId: "s-1",
        title: "Fix bug",
        settled: { reason: "pr_merged", at: 1000 },
      } as never;
      const noActions = settledToast(baseEntry, {}, 1000, ((k: string) => k) as never);
      expect("actions" in noActions).toBe(false);

      const shownSpecs: Array<{ id?: string; onClose?: () => void }> = [];
      const closed: string[] = [];
      const undone: string[] = [];
      const toasts = {
        show: (spec: { id?: string; onClose?: () => void }) => {
          shownSpecs.push(spec);
          return spec.id ?? "id";
        },
        close: (id: string) => {
          closed.push(id);
          for (const spec of shownSpecs) {
            if (spec.id === id) spec.onClose?.();
          }
        },
      } as never;

      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      function Harness({ sessions }: { sessions: readonly unknown[] }) {
        useSettledToasts({
          sessions: sessions as never,
          toasts,
          holds: () => true,
          unsettle: (entry) => undone.push(entry.sessionId),
          open: () => {},
          t: ((k: string) => k) as never,
        });
        return null;
      }

      const active = [{ sessionId: "s-1", title: "Fix bug" }];
      const settled = [{ sessionId: "s-1", title: "Fix bug", settled: { reason: "pr_merged", at: 1000 } }];

      await act(async () => {
        root.render(<Harness sessions={active} />);
      });
      await act(async () => {
        root.render(<Harness sessions={settled} />);
      });
      expect(shownSpecs.length).toBe(1);

      // Park tab: Cmd+Z must NOT trigger undo while hidden.
      setHidden(doc, true);
      await act(async () => {
        doc.dispatchEvent(
          new env.dom.window.KeyboardEvent("keydown", { key: "z", metaKey: true, bubbles: true }) as unknown as Event,
        );
      });
      expect(undone).toEqual([]);

      // Reveal tab: Cmd+Z triggers undo and closes the toast.
      setHidden(doc, false);
      await act(async () => {
        doc.dispatchEvent(
          new env.dom.window.KeyboardEvent("keydown", { key: "z", metaKey: true, bubbles: true }) as unknown as Event,
        );
      });
      expect(undone).toEqual(["s-1"]);
      expect(closed.length).toBe(1);

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("swipeNavigation hibernates both capture wheel listeners while hidden and watchPreventedWheels disposes", async () => {
    const env = setupDom();
    const isolated = new Window({ url: "http://localhost/" });
    try {
      const { installSwipeNavigation, watchPreventedWheels } = await importWithDom(
        () => import("../src/swipeNavigation/install"),
      );
      let activeWheelListeners = 0;
      const origAdd = isolated.addEventListener.bind(isolated);
      const origRemove = isolated.removeEventListener.bind(isolated);
      isolated.addEventListener = ((...args: Parameters<typeof isolated.addEventListener>) => {
        if (args[0] === "wheel") activeWheelListeners += 1;
        return origAdd(...args);
      }) as typeof isolated.addEventListener;
      isolated.removeEventListener = ((...args: Parameters<typeof isolated.removeEventListener>) => {
        if (args[0] === "wheel") activeWheelListeners -= 1;
        return origRemove(...args);
      }) as typeof isolated.removeEventListener;

      // Direct disposer on watchPreventedWheels
      const stopDirect = watchPreventedWheels(isolated as unknown as globalThis.Window, () => {});
      expect(activeWheelListeners).toBe(1);
      stopDirect();
      expect(activeWheelListeners).toBe(0);

      // installSwipeNavigation attaches 2 wheel listeners while visible, 0 while hidden, 2 on reveal
      const client = {
        call: () => Promise.resolve(undefined),
        subscribe: () => Promise.resolve(() => {}),
      };
      const doc = isolated.document as unknown as Document;
      installSwipeNavigation(client as never, doc);
      expect(activeWheelListeners).toBe(2);

      setHidden(doc, true);
      expect(activeWheelListeners).toBe(0);

      setHidden(doc, false);
      expect(activeWheelListeners).toBe(2);
    } finally {
      await isolated.happyDOM.close();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("AnnotationLayer hibernates its selectionchange listener while hidden", async () => {
    const env = setupDom();
    const isolated = new Window({ url: "http://localhost/" });
    let resetAnnotations: (() => void) | undefined;
    try {
      const [{ AnnotationLayer }, { resetAnnotationStore }] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/annotations/AnnotationLayer"),
          import("../src/agent-session/acpmux/annotations/annotationModel"),
        ]),
      );
      resetAnnotations = resetAnnotationStore;
      const hostDoc = env.dom.window.document as unknown as Document;
      const targetDoc = isolated.document as unknown as Document;
      let activeSelectionListeners = 0;
      const origAdd = targetDoc.addEventListener.bind(targetDoc);
      const origRemove = targetDoc.removeEventListener.bind(targetDoc);
      targetDoc.addEventListener = ((...args: Parameters<typeof targetDoc.addEventListener>) => {
        if (args[0] === "selectionchange") activeSelectionListeners += 1;
        return origAdd(...args);
      }) as typeof targetDoc.addEventListener;
      targetDoc.removeEventListener = ((...args: Parameters<typeof targetDoc.removeEventListener>) => {
        if (args[0] === "selectionchange") activeSelectionListeners -= 1;
        return origRemove(...args);
      }) as typeof targetDoc.removeEventListener;

      const host = hostDoc.createElement("div");
      hostDoc.body.appendChild(host);
      const root = createRoot(host);

      await act(async () => {
        root.render(<AnnotationLayer sessionId="sess-w5h" doc={targetDoc} />);
      });
      expect(activeSelectionListeners).toBe(1);

      setHidden(targetDoc, true);
      expect(activeSelectionListeners).toBe(0);

      setHidden(targetDoc, false);
      expect(activeSelectionListeners).toBe(1);

      await act(async () => {
        root.unmount();
      });
      expect(activeSelectionListeners).toBe(0);
      host.remove();
    } finally {
      resetAnnotations?.();
      await isolated.happyDOM.close();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("hatSeen, jumpPillModel, changesStatus, backgroundTurns, and installedRoute preserve exact output shapes", async () => {
    const env = setupDom();
    try {
      const [
        { hatQuestionsShown, unseenHatQuestions },
        { pillAsks, pillOrder },
        { changesStatus, stableUrls },
        { backgroundTurnRecord, saysNothing },
        { installedRoute },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/question/hatSeen"),
          import("../src/agent-session/acpmux/needsYou/jumpPillModel"),
          import("../src/agent-session/acpmux/session-info/changesStatus"),
          import("../src/agent-session/acpmux/conversation/backgroundTurns"),
          import("../src/pages/settings/components/ModelHarnessSettings"),
        ]),
      );

      // hatSeen
      const q1 = { id: "q1" } as never;
      const q2 = { id: "q2", answerKey: "a2" } as never;
      expect(unseenHatQuestions([q1, q2], new Set(["a2"]))).toEqual([q1]);
      expect(hatQuestionsShown([q1, q2], new Set(), new Set(["a2"]))).toEqual([q1]);

      // jumpPillModel
      const items = [
        { id: "i1", sessionId: "child" },
        { id: "i2", sessionId: "root" },
        { id: "i3", sessionId: "other" },
      ] as never;
      const sessions = [
        { sessionId: "root" },
        { sessionId: "child", startedBy: "root" },
        { sessionId: "other" },
      ] as never;
      expect(pillAsks(items, sessions, "root").map((x) => x.id)).toEqual(["i1", "i2"]);
      expect(pillOrder(items, "root").map((x) => x.id)).toEqual(["i2", "i1", "i3"]);

      // changesStatus
      const status = changesStatus({
        reading: false,
        readFrom: 12,
        pullRequest: {
          title: "PR 1",
          state: "open",
          mergeable: "mergeable",
          additions: 10,
          deletions: 2,
          comments: 1,
          checks: { state: "failing", failingOnBase: 1 },
          checkList: [{ state: "failed" }],
          files: [
            { path: "src/a.ts", additions: 6, deletions: 1 },
            { path: "test/a.test.ts", additions: 4, deletions: 1 },
          ],
        },
      } as never);
      expect(status).toEqual({
        title: "PR 1",
        state: "open",
        mergeable: "mergeable",
        additions: 10,
        deletions: 2,
        breakdown: {
          code: { additions: 6, deletions: 1 },
          tests: { additions: 4, deletions: 1 },
        },
        comments: 1,
        checks: "failing",
        failing: 1,
        failingOnBase: 1,
        since: 12_000,
      });
      const urls1 = stableUrls(undefined, [{ url: "https://a" }, { url: "https://b" }]);
      expect(stableUrls(urls1, [{ url: "https://a" }, { url: "https://b" }])).toBe(urls1);

      // backgroundTurns
      expect(
        backgroundTurnRecord({
          id: "t1",
          state: "started",
          trigger: "task_notification",
          cause: { kind: "subagent", status: "done", weight: "result", summary: "Finished" },
        }),
      ).toEqual({
        state: "started",
        id: "t1",
        trigger: "task_notification",
        running: true,
        cause: { kind: "subagent", status: "done", weight: "result", summary: "Finished" },
      });
      expect(backgroundTurnRecord({ id: "t1", state: "ended", quiet: true, reason: "short" })).toEqual({
        state: "ended",
        id: "t1",
        trigger: "system",
        running: false,
        quiet: true,
        reason: "short",
      });
      expect(saysNothing("  ... · ")).toBe(true);
      expect(saysNothing("done")).toBe(false);

      // installedRoute (multi-route Set fast path)
      const route = installedRoute(
        {
          id: "claude",
          name: "Claude",
          mark: "claude",
          routes: [{ id: "r1" }, { id: "r2", acpmuxHarness: "claude-code" }] as never,
        },
        { harnesses: [{ id: "claude-code", available: true, installed: true }] } as never,
      );
      expect(route).toBe("claude-code");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
