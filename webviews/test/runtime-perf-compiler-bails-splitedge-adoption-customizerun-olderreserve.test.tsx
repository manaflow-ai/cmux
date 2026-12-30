// Regression coverage for Wave 5L runtime performance fixes:
// - React Compiler bailout eliminations (useWebSwapHold, useNativeFinalFocus, bootstrap, SplitEdge)
// - Hot-path ??= and conditional spread cuts (adoption, customizeRun, subagentScope, childRows, ChatCards, retryState, sentFromHarness, olderReserve, useMachineCard, SinceDivider, scrollQuiet)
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

describe("Wave 5L: React Compiler bail fixes and hot-path spread/??= cuts", () => {
  test("SplitEdge applies stored width on mount, resets on double-click, and cleans up property on unmount", async () => {
    const env = setupDom();
    const pane = env.dom.window.document.createElement("div");
    env.dom.window.document.body.appendChild(pane);
    const root = createRoot(pane as unknown as Element);
    const key = "w5l.splitEdge.width";
    try {
      env.dom.window.localStorage.setItem(key, "420");
      const { SplitEdge } = await importWithDom(() => import("../src/ui/SplitEdge"));
      await act(async () => {
        root.render(<SplitEdge side="left" property="--pane-w" storageKey={key} min={200} max={500} />);
      });
      expect(pane.style.getPropertyValue("--pane-w")).toBe("420px");

      const edge = pane.querySelector(".ui-split-edge");
      expect(edge).not.toBeNull();
      await act(async () => {
        edge!.dispatchEvent(new env.dom.window.MouseEvent("dblclick", { bubbles: true }));
      });
      expect(pane.style.getPropertyValue("--pane-w")).toBe("");
      expect(env.dom.window.localStorage.getItem(key)).toBeNull();

      await act(async () => {
        root.unmount();
      });
      expect(pane.style.getPropertyValue("--pane-w")).toBe("");
    } finally {
      await act(async () => {
        root.unmount();
      });
      env.dom.window.localStorage.removeItem(key);
      pane.remove();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("useNativeFinalFocus focuses latest target element on close after re-render", async () => {
    const env = setupDom();
    const host = env.dom.window.document.createElement("div");
    const first = env.dom.window.document.createElement("button");
    const second = env.dom.window.document.createElement("button");
    env.dom.window.document.body.appendChild(host);
    env.dom.window.document.body.appendChild(first);
    env.dom.window.document.body.appendChild(second);
    const root = createRoot(host as unknown as Element);
    try {
      const { useNativeFinalFocus } = await importWithDom(() => import("../src/ui/useNativeFinalFocus"));
      const targetRef: { current: HTMLElement | null } = { current: first as unknown as HTMLElement };
      let focusedSecond = false;
      second.focus = () => {
        focusedSecond = true;
      };
      function Probe({ open, target }: { open: boolean; target: { current: HTMLElement | null } }) {
        useNativeFinalFocus(open, target);
        return null;
      }
      await act(async () => {
        root.render(<Probe open={true} target={targetRef} />);
      });
      const nextRef: { current: HTMLElement | null } = { current: second as unknown as HTMLElement };
      await act(async () => {
        root.render(<Probe open={true} target={nextRef} />);
      });
      await act(async () => {
        root.render(<Probe open={false} target={nextRef} />);
      });
      expect(focusedSecond).toBe(true);
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
      first.remove();
      second.remove();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("adoption, customizeRun, subagentScope, retryState, sentFromHarness, olderReserve preserve exact field shapes", async () => {
    const env = setupDom();
    try {
      const [adoption, customizeRun, subagentScope, retryState, sentFromHarness, olderReserve] = await importWithDom(
        () =>
          Promise.all([
            import("../src/agent-session/acpmux/newtab/adoption"),
            import("../src/agent-session/acpmux/conversation/customizeRun"),
            import("../src/agent-session/acpmux/session-info/subagentScope"),
            import("../src/agent-session/acpmux/subagents/retryState"),
            import("../src/agent-session/acpmux/conversation/sentFromHarness"),
            import("../src/agent-session/acpmux/conversation/olderReserve"),
          ]),
      );

      const adopted = adoption.sessionAdoption({ sessionId: "s-1", revealTurn: "t-2", subagentTone: 1 });
      expect(adopted).toEqual({ sessionId: "s-1", revealTurn: "t-2", subagentTone: 1 });
      expect("tail" in (adopted ?? {})).toBe(false);

      const s1 = customizeRun.runReducer(customizeRun.idleRun, {
        type: "done",
        run: { customize: "try", target: "pr:42" },
        ok: true,
      });
      expect(s1).toEqual({ phase: "tried", back: "tried", failed: false, target: "pr:42", pr: "pr:42" });
      const s2 = customizeRun.runReducer(s1, { type: "start" });
      expect("running" in s2).toBe(false);
      expect(s2.pr).toBe("pr:42");

      const sum = subagentScope.subagentSummary(
        { sessionId: "chat-1", cwd: "/repo", branch: "main" },
        { id: "sub-1", isolated: true } as never,
        [],
      );
      expect(sum).toEqual({ sessionId: "chat-1:subagent:sub-1", cwd: "/repo" });
      expect("branch" in (sum ?? {})).toBe(false);

      const r1 = retryState.readRetry({ attempt: 2, of: 4, reason: "capacity" });
      expect(r1).toEqual({ attempt: 2, of: 4, reason: "capacity" });
      expect("nextAt" in (r1 ?? {})).toBe(false);
      expect(retryState.refusalNote({ code: "retry.nothing_failed", data: { why: "forgotten" } })).toBe("retry.gone");
      const plainFailed = retryState.sessionRetry({ state: "failed" });
      expect(plainFailed).toBe(retryState.sessionRetry({ state: "failed" }));

      const sf = sentFromHarness.sentFrom({
        promptId: "p-1",
        claimed: { harness: "claude-code", entrypoint: "claude-desktop", sessionId: "cs-1" },
        checked: { app: "Claude.app" },
      });
      expect(sf).toEqual({
        promptId: "p-1",
        harness: "claude-code",
        label: "Claude desktop",
        sessionId: "cs-1",
        checked: { app: "Claude.app" },
        confirmed: true,
      });
      expect("hostSessionId" in (sf ?? {})).toBe(false);

      const res = olderReserve.olderReserve(undefined, {
        sessionId: "s1",
        rows: [{ id: "u1", kind: "user", version: 1, at: 1 } as never],
        rowTop: () => 0,
        rowsHeight: 200,
        canLoadOlder: true,
        earlier: 2,
      });
      expect(res.reserve).toBeGreaterThan(0);
      expect(res.state?.prompts).toBe(3);
      expect("unseeded" in (res.state ?? {})).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
