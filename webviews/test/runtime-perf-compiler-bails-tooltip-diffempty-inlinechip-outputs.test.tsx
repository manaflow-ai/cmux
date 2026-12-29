// Regression coverage for Wave 5J runtime performance fixes:
// - React Compiler bailout eliminations (ExtensionsCard, linkOverlays, AgentIntegrations, DiffEmptyState, Tooltip, PreviewApp)
// - Hot-path ??= and spread/allocation cuts (typingSignal, heldWhileScrolling, runMessages, diff-languages/registry, quickActions, outputs, InlineChip)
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
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: dom.window.PointerEvent,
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

describe("Wave 5J: compiler bail fixes and hot-path ??=/spread cuts", () => {
  test("Tooltip hoverBridgeMarker returns stable empty object when undefined and marker when set", async () => {
    const env = setupDom();
    try {
      const { hoverBridgeMarker } = await importWithDom(() => import("../src/ui/Tooltip"));
      expect(hoverBridgeMarker(undefined)).toBe(hoverBridgeMarker(undefined));
      expect(hoverBridgeMarker(undefined)).toEqual({});
      expect(hoverBridgeMarker(7)).toEqual({ "data-cmux-hover-bridge": 7 });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("DiffEmptyState chooses folder, opens diff, and surfaces DIFF_NOT_A_REPO cleanly", async () => {
    const env = setupDom();
    try {
      const [{ DiffEmptyState }, { DIFF_CHOOSE_FOLDER_OP, DIFF_NOT_A_REPO, DIFF_OPEN_OP, DIFF_RECENTS_OP }] =
        await importWithDom(() =>
          Promise.all([import("../src/viewer-empty/DiffEmptyState"), import("../src/viewer-empty/ops")]),
        );

      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      const openedConfigs: unknown[] = [];
      let failOpen = false;
      const client = {
        call: (op: string) => {
          if (op === DIFF_RECENTS_OP) return Promise.resolve({ items: [], home: "/Users/dev" });
          if (op === DIFF_CHOOSE_FOLDER_OP) return Promise.resolve({ path: "/Users/dev/repo" });
          if (op === DIFF_OPEN_OP) {
            if (failOpen) return Promise.reject({ code: DIFF_NOT_A_REPO, message: "not a repo" });
            return Promise.resolve({ repoRoot: "/Users/dev/repo" });
          }
          return Promise.resolve(null);
        },
      } as never;
      const strings = {
        language: "en-US",
        t: (key: string) => key,
        format: (key: string, ...args: string[]) => `${key}:${args.join(",")}`,
      } as never;

      await act(async () => {
        root.render(
          <DiffEmptyState
            client={client}
            strings={strings}
            label={(key: string) => key}
            onOpened={(config) => openedConfigs.push(config)}
          />,
        );
        await flushMicrotasks();
      });

      const chooseBtn = host.querySelector<HTMLButtonElement>(".ve-button-primary")!;
      await act(async () => {
        chooseBtn.click();
        await flushMicrotasks();
      });
      expect(host.querySelector(".ve-step")).not.toBeNull();

      failOpen = true;
      const openBtn = host.querySelector<HTMLButtonElement>(".ve-actions .ve-button-primary")!;
      await act(async () => {
        openBtn.click();
        await flushMicrotasks();
      });
      expect(openBtn.disabled).toBe(false);
      expect(openedConfigs.length).toBe(0);

      failOpen = false;
      await act(async () => {
        openBtn.click();
        await flushMicrotasks();
      });
      expect(openedConfigs).toEqual([{ repoRoot: "/Users/dev/repo" }]);

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("InlineChip preserves exact loading, instant, and ready attributes without conditional spreads", async () => {
    const env = setupDom();
    try {
      const { InlineChip } = await importWithDom(() => import("../src/agent-session/acpmux/composer/InlineChip"));
      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      await act(async () => {
        root.render(
          <InlineChip
            id="chip-1"
            attachment={undefined}
            pending={
              {
                id: "chip-1",
                name: "shot.png",
                image: true,
                preview: "blob:shot",
                size: { width: 200, height: 100 },
              } as never
            }
            onRemove={() => {}}
            onCancel={() => {}}
            onExpand={() => {}}
            codex={false}
            originalFailed={undefined}
          />,
        );
      });

      const chip = host.querySelector<HTMLElement>(".acpmux-md-inline-chip")!;
      expect(chip.getAttribute("data-state")).toBe("loading");
      expect(chip.getAttribute("data-instant")).toBe("");
      expect(chip.getAttribute("data-sized")).toBe("");
      expect(chip.hasAttribute("data-video-shape")).toBe(false);
      expect(chip.hasAttribute("data-still-trying")).toBe(false);

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("TypingSignal, ReaderScroll, quickActions, outputsSection, and runMessages preserve exact semantics without ??=", async () => {
    const env = setupDom();
    try {
      const [{ TypingSignal }, { ReaderScroll }, { withMode }, { outputsSection }, { stepActivity }] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/guest/typingSignal"),
            import("../src/agent-session/acpmux/summary/heldWhileScrolling"),
            import("../src/agent-session/acpmux/header/quickActions"),
            import("../src/agent-session/acpmux/session-info/native/outputs"),
            import("../src/pages/home-channels/runMessages"),
          ]),
        );
      const doc = env.dom.window.document as unknown as Document;

      // TypingSignal
      const sent: boolean[] = [];
      let fakeNow = 10_000;
      const pendingTimers = new Map<number, () => void>();
      let tid = 1;
      const signal = new TypingSignal(
        (on) => {
          sent.push(on);
          return true;
        },
        {
          set: (fn) => {
            const id = tid++;
            pendingTimers.set(id, fn);
            return id;
          },
          clear: (id) => {
            pendingTimers.delete(id as number);
          },
          now: () => fakeNow,
        },
      );
      signal.input("hello");
      expect(sent).toEqual([true]);
      setHidden(doc, true);
      signal.dispose();
      expect(pendingTimers.size).toBe(0);
      setHidden(doc, false);

      // ReaderScroll
      const rs = new ReaderScroll(
        {
          setTimer: (fn) => {
            const id = tid++;
            pendingTimers.set(id, fn);
            return id;
          },
          clearTimer: (id) => {
            pendingTimers.delete(id as number);
          },
        },
        100,
      );
      rs.scrolled();
      expect(rs.read()).toBe(true);
      setHidden(doc, true);
      expect(rs.read()).toBe(false);
      setHidden(doc, false);
      rs.release();

      // quickActions.withMode
      const list = [{ id: "terminal" as const, mode: "toggle" as const }];
      expect(withMode(list, "terminal", "toggle")).toBe(list);
      expect(withMode(list, "terminal", "open")).toEqual([{ id: "terminal", mode: "open" }]);

      // outputsSection untitled fallback
      const actions = { add: (id: string) => id } as never;
      const section = outputsSection(
        {
          files: [],
          links: [],
          artifacts: 0,
          documents: [
            { key: "d1", artifact: { kind: "markdown", content: "# hi" } },
            { key: "d2", title: "Spec", artifact: { kind: "markdown", content: "# spec" } },
          ] as never,
          onOpenDocument: () => {},
          open: true,
        },
        actions,
        ((k: string) => k) as never,
      );
      expect(section?.rows.map((r) => r.title)).toEqual(["render.untitled", "Spec"]);

      // runMessages.stepActivity lazy inputSummary serialization
      const item = stepActivity({
        id: "st-1",
        rev: 1,
        kind: "tool",
        status: "done",
        tool: { name: "Bash", kind: "execute", input: { command: "echo hi" }, files: [] },
      } as never);
      expect(item.tool?.inputSummary).toBe("echo hi");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
