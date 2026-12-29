// Regression coverage for Wave 5K runtime performance fixes:
// - React Compiler bailout eliminations (FindBar, useDiffFind, freshness, useOwnedEndpoint, OpenInApp, host, signInReadiness, useAccountSignIn, fullFiles, SceneChoreography)
// - Hot-path ??= and conditional spread cuts (toolItems, ImportCards, Select, HistoryScreen, pendingMessages)
import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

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

describe("Wave 5K: React Compiler bail eliminations and hot-path spread/??= cuts", () => {
  test("FindBar renders match counts, invokes controller callbacks, and binds/clears findBarRef", async () => {
    const env = setupDom();
    const host = env.dom.window.document.createElement("div");
    env.dom.window.document.body.appendChild(host);
    const root = createRoot(host as unknown as Element);
    try {
      const { FindBar } = await importWithDom(() => import("../src/find/FindBar"));
      const bound: Array<HTMLElement | null> = [];
      let nextCalls = 0;
      let prevCalls = 0;
      let closeCalls = 0;
      const queries: string[] = [];
      const controller = {
        matches: [
          { itemId: "a", lineNumber: 1, side: "additions" as const, start: 0, end: 3 },
          { itemId: "a", lineNumber: 2, side: "additions" as const, start: 0, end: 3 },
        ],
        activeIndex: 0,
        activeMatch: { itemId: "a", lineNumber: 1, side: "additions" as const, start: 0, end: 3 },
        setQuery: (q: string) => queries.push(q),
        goToNext: () => {
          nextCalls += 1;
        },
        goToPrevious: () => {
          prevCalls += 1;
        },
        closeFind: () => {
          closeCalls += 1;
        },
        findBarRef: (el: HTMLElement | null) => {
          bound.push(el);
        },
      };
      const label = (key: string) => (key === "findCount" ? "{current}/{total}" : key);
      await act(async () => {
        root.render(<FindBar controller={controller as never} label={label as never} query="foo" requestToken={0} />);
      });
      expect(bound.length).toBe(1);
      expect(bound[0]?.id).toBe("diff-find-anchor");
      expect(host.querySelector("#diff-find-count")?.textContent).toBe("1/2");

      const buttons = host.querySelectorAll("button");
      await act(async () => {
        buttons[0]?.click();
        buttons[1]?.click();
        buttons[2]?.click();
      });
      expect(prevCalls).toBe(1);
      expect(nextCalls).toBe(1);
      expect(closeCalls).toBe(1);

      await act(async () => {
        root.unmount();
      });
      expect(bound[bound.length - 1]).toBeNull();
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("useOwnedEndpoint tracks closed getter, discard, keep, and updated remove callback across re-renders", async () => {
    const env = setupDom();
    const host = env.dom.window.document.createElement("div");
    env.dom.window.document.body.appendChild(host);
    const root = createRoot(host as unknown as Element);
    try {
      const { useOwnedEndpoint } = await importWithDom(() => import("../src/pages/shared/useOwnedEndpoint"));
      const removed: string[] = [];
      let captured: ReturnType<typeof useOwnedEndpoint> | undefined;
      function Probe({ tag }: { tag: string }) {
        captured = useOwnedEndpoint((id) => {
          removed.push(`${tag}:${id}`);
        });
        return null;
      }
      await act(async () => {
        root.render(<Probe tag="v1" />);
      });
      expect(captured?.closed).toBe(false);
      const firstApi = captured;
      await act(async () => {
        root.render(<Probe tag="v2" />);
      });
      expect(captured).toBe(firstApi);
      captured!.claim("ep-1");
      captured!.discard();
      captured!.claim("ep-2");
      await act(async () => {
        root.unmount();
      });
      expect(captured?.closed).toBe(true);
      await new Promise<void>((resolve) => queueMicrotask(resolve));
      await new Promise<void>((resolve) => queueMicrotask(resolve));
      expect(removed).toEqual(["v2:ep-1", "v2:ep-2"]);
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("toolItems, parseImportCards, and pendingMessages preserve exact semantics without spreads or ??=", async () => {
    const env = setupDom();
    try {
      const [toolItems, importCards, pendingMessages] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/direct/toolItems"),
          import("../src/ui/ImportCards"),
          import("../src/agent-session/acpmux/conversation/pendingMessages"),
        ]),
      );
      const merged1 = toolItems.mergeToolItem(
        undefined,
        {
          title: "Edit",
          kind: "edit",
          status: "in_progress",
          rawInput: { file_path: "a.ts", old_string: "x", new_string: "y" },
          _meta: { claude: { tool: "Edit" }, acpmux: { canonicalPath: "/repo/a.ts" } },
        },
        "call-1",
        "",
        100,
      );
      expect(merged1.tool?.provenance).toEqual({ claudeTool: "Edit" });
      expect(merged1.tool?.inputPath).toEqual({ path: "a.ts", canonical: "/repo/a.ts" });
      expect("recipient" in (merged1.tool ?? {})).toBe(false);
      expect(merged1.tool?.diffs?.[0]?.canonical).toBe("/repo/a.ts");

      const thoughts = toolItems.appendThought([], "hello", 50);
      const thoughts2 = toolItems.appendThought(thoughts, " world", 75);
      expect(thoughts2).toEqual([{ kind: "thought", text: "hello world", startedAt: 50, endedAt: 75 }]);

      const parsed = importCards.parseImportCards({
        title: "Import",
        scanning: true,
        cards: [
          {
            id: "chrome",
            kind: "browser",
            title: "Chrome",
            facts: "2 profiles",
            benefit: "Keep bookmarks",
            state: "ready",
            progress: 0.5,
            dismissed: false,
          },
        ],
      });
      expect(parsed?.scanning).toBe(true);
      expect("empty" in (parsed ?? {})).toBe(false);
      expect(parsed?.cards[0]?.progress).toBe(0.5);
      expect("reason" in (parsed?.cards[0] ?? {})).toBe(false);

      const row1 = {
        id: "r1",
        version: 1,
        at: 1,
        kind: "user" as const,
        steer: "waiting" as const,
        steerPromptId: "p1",
        incoming: { kind: "message" as const, message: { name: "A", text: "hi" } },
      };
      const row2 = {
        id: "r2",
        version: 1,
        at: 2,
        kind: "user" as const,
        steer: "waiting" as const,
        steerPromptId: "p1",
        incoming: { kind: "message" as const, message: { name: "A", text: "dup" } },
      };
      const deduped = pendingMessages.dedupeMessages([row1 as never, row2 as never]);
      expect(deduped.length).toBe(1);
      expect(deduped[0]?.id).toBe("r1");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
