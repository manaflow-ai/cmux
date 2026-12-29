// Regression coverage for Wave 5G runtime performance fixes:
// - React Compiler bailout eliminations (ConnectPill, MediaCompare, PortField, DepthLayer, SendLater)
// - Parked-tab keydown hibernation (focusRoute, readAloud, useListJumpUp)
// - Hot-path allocation / spread / Set lookup cuts (computerStatus, gitWrite, subsessionCalls)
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

describe("Wave 5G: compiler bail fixes, keydown hibernation, and hot-path spread/Set cuts", () => {
  test("ConnectPill, MediaCompare, PortField, and DepthLayer preserve exact DOM semantics", async () => {
    const env = setupDom();
    try {
      const [{ ConnectPill }, { MediaCompare }, { PortField }, { DepthLayer, DRIFT_S, PARALLAX_PX }] =
        await importWithDom(() =>
          Promise.all([
            import("../src/pages/shared/connect/ConnectPill"),
            import("../src/ui/MediaCompare"),
            import("../src/pages/cloud/sectionParts"),
            import("../src/ui/motion/DepthLayer"),
          ]),
        );

      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      const submitted: number[] = [];
      let resolveSubmit: ((ok: boolean) => void) | undefined;
      const onSubmit = (port: number) => {
        submitted.push(port);
        return new Promise<boolean>((resolve) => {
          resolveSubmit = resolve;
        });
      };

      await act(async () => {
        root.render(
          <div>
            <ConnectPill status="connected" label="Connected" hint="Expires soon" dataPrefix="custom" />
            <MediaCompare
              after={{ src: "/a.png", alt: "After" }}
              before={{ src: "/b.png", alt: "Before" }}
              labels={{ before: "Before", after: "After", drag: "Drag", show: "Show" }}
              fit="contain"
            />
            <PortField
              label="Port"
              button="+"
              inputClass="in"
              buttonClass="btn"
              busyLabel="Working"
              onSubmit={onSubmit}
            />
            <DepthLayer look="still" />
          </div>,
        );
      });

      const pill = host.querySelector(".connect-pill") as HTMLElement;
      expect(pill.getAttribute("data-custom-status")).toBe("");
      expect(pill.getAttribute("data-connect-pill")).toBe("connected");

      const imgs = host.querySelectorAll<HTMLImageElement>(".ui-compare img");
      expect(imgs.length).toBe(2);
      expect(imgs[0]?.getAttribute("loading")).toBe("eager");
      expect(imgs[1]?.getAttribute("loading")).toBe("eager");

      const depth = host.querySelector(".ui-depth") as HTMLElement;
      expect(depth.style.getPropertyValue("--ui-depth-drift")).toBe(`${DRIFT_S}s`);
      expect(depth.style.getPropertyValue("--ui-depth-lean")).toBe(`${PARALLAX_PX}px`);

      const input = host.querySelector<HTMLInputElement>(".cloud-port-input")!;
      const button = host.querySelector<HTMLButtonElement>(".cloud-button")!;
      const setter = Object.getOwnPropertyDescriptor(env.dom.window.HTMLInputElement.prototype, "value")?.set;
      await act(async () => {
        setter?.call(input, "ab3000!");
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(input.value).toBe("3000");
      expect(button.disabled).toBe(false);

      await act(async () => {
        button.click();
      });
      expect(submitted).toEqual([3000]);
      expect(button.getAttribute("aria-busy")).toBe("true");

      await act(async () => {
        resolveSubmit?.(true);
        await flushMicrotasks();
      });
      expect(input.value).toBe("");
      expect(button.getAttribute("aria-busy")).toBe("false");

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("SendLater presets and formatting preserve Sunday/weekday/year semantics", async () => {
    const env = setupDom();
    try {
      const { sendLaterPresets, sendLaterTime } = await importWithDom(
        () => import("../src/pages/home-channels/SendLater"),
      );
      // Wednesday -> includes Monday preset (4 entries)
      const wed = new Date(2026, 9, 14, 10, 0, 0);
      const wedPresets = sendLaterPresets(wed);
      expect(wedPresets.map((p) => p.key)).toEqual([
        "sendLater.inOneHour",
        "sendLater.inThreeHours",
        "sendLater.tomorrow",
        "sendLater.monday",
      ]);

      // Sunday -> tomorrow IS Monday (3 entries)
      const sun = new Date(2026, 9, 18, 10, 0, 0);
      const sunPresets = sendLaterPresets(sun);
      expect(sunPresets.map((p) => p.key)).toEqual([
        "sendLater.inOneHour",
        "sendLater.inThreeHours",
        "sendLater.tomorrow",
      ]);

      const sameDay = sendLaterTime(new Date(2026, 9, 14, 14, 30).getTime(), wed, "en-US");
      const sameWeek = sendLaterTime(new Date(2026, 9, 16, 9, 0).getTime(), wed, "en-US");
      const nextYear = sendLaterTime(new Date(2027, 0, 5, 9, 0).getTime(), wed, "en-US");
      expect(sameDay).toContain("2:30");
      expect(sameWeek).toMatch(/Fri/);
      expect(nextYear).toContain("2027");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("focusRoute hibernates its capture keydown watcher while the document is hidden", async () => {
    const env = setupDom();
    const isolated = new Window({ url: "http://localhost/" });
    try {
      const { focusRoute } = await importWithDom(() => import("../src/ui/focusRoute"));
      const doc = isolated.document as unknown as Document;
      doc.body.innerHTML = `<textarea id="prompt"></textarea><button id="btn">Go</button>`;
      const prompt = doc.getElementById("prompt") as HTMLTextAreaElement;
      const btn = doc.getElementById("btn") as HTMLButtonElement;

      prompt.focus();
      // Initial focusRoute binds visibility + keydown watcher on isolated window.
      expect(focusRoute(prompt, "person", "init")).toBe(true);

      // Typing while visible arms the typing grace window.
      isolated.dispatchEvent(new isolated.KeyboardEvent("keydown", { key: "a", bubbles: true }));
      expect(focusRoute(btn, "system", "steal while visible")).toBe(false);
      expect(doc.activeElement).toBe(prompt);

      // Parking the tab detaches keydown and clears stale typing grace.
      setHidden(doc, true);
      isolated.dispatchEvent(new isolated.KeyboardEvent("keydown", { key: "b", bubbles: true }));
      expect(focusRoute(btn, "system", "allowed while hidden")).toBe(true);
      expect(doc.activeElement).toBe(btn);

      // Revealing the tab re-attaches keydown so typing guards again.
      prompt.focus();
      setHidden(doc, false);
      isolated.dispatchEvent(new isolated.KeyboardEvent("keydown", { key: "c", bubbles: true }));
      expect(focusRoute(btn, "system", "refused after reveal")).toBe(false);
      expect(doc.activeElement).toBe(prompt);
    } finally {
      await isolated.happyDOM.close();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("readAloud hibernates Escape keydown while parked and omits undefined lang in host RPC", async () => {
    const env = setupDom();
    try {
      const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
      (
        env.dom.window as unknown as { cmuxAcpmuxActions?: Record<string, (p: Record<string, unknown>) => void> }
      ).cmuxAcpmuxActions = {
        "readAloud.speak": (params) => calls.push({ method: "readAloud.speak", params }),
        "readAloud.stop": (params) => calls.push({ method: "readAloud.stop", params }),
      };

      const { readAloud, setReadAloudState, stopReadingAloud } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/readAloud"),
      );

      setReadAloudState({ id: null });
      readAloud("msg-1", "Hello world");
      expect(calls[0]).toEqual({ method: "readAloud.speak", params: { id: "msg-1", text: "Hello world" } });
      expect("lang" in (calls[0]?.params ?? {})).toBe(false);

      // Park the tab: Escape must NOT stop reading while hidden.
      setHidden(env.dom.window.document as unknown as Document, true);
      env.dom.window.dispatchEvent(new env.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      expect(calls.length).toBe(1);

      // Reveal the tab: Escape stops reading and removes listeners cleanly.
      setHidden(env.dom.window.document as unknown as Document, false);
      env.dom.window.dispatchEvent(new env.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      expect(calls[1]).toEqual({ method: "readAloud.stop", params: {} });

      stopReadingAloud();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("useListJumpUp hibernates its Escape jump-back listener while hidden", async () => {
    const env = setupDom();
    let resetUnread: (() => void) | undefined;
    try {
      const [
        { useListJumpUp },
        { EXPERIMENTS_STORAGE_KEY },
        { jumpUpButton },
        { SINCE_DIVIDER },
        { resetUnreadForTest },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/list/useListJumpUp"),
          import("../src/experiments/experiment"),
          import("../src/agent-session/acpmux/jumpUp.experiment"),
          import("../src/agent-session/acpmux/model"),
          import("../src/agent-session/acpmux/conversation/unreadState"),
        ]),
      );
      resetUnread = resetUnreadForTest;
      resetUnreadForTest();
      env.dom.window.localStorage.setItem(EXPERIMENTS_STORAGE_KEY, JSON.stringify({ [jumpUpButton.id]: "on" }));

      let toLatestCalls = 0;
      const rows = [
        { id: "r1", kind: "user", text: "hello" },
        { id: SINCE_DIVIDER, kind: "since" },
        { id: "r2", kind: "assistant", text: "world" },
      ] as unknown as Parameters<typeof useListJumpUp>[2]["rows"];
      const layout = {
        totalHeight: 600,
        geometry: {
          topAt: (index: number) => index * 200,
          heightAt: () => 200,
        },
      } as unknown as Parameters<typeof useListJumpUp>[2]["layout"];
      const engine = {
        following: true,
        place: () => null,
        placeUnder: () => undefined,
        showsPoint: () => false,
        watch: () => () => {},
        scrollToRow: () => {},
      } as unknown as Parameters<typeof useListJumpUp>[0];

      const scroller = { current: null as HTMLElement | null };
      let latestApi: ReturnType<typeof useListJumpUp> | undefined;
      function Harness() {
        latestApi = useListJumpUp(engine, scroller, {
          rows,
          layout,
          viewHeight: 300,
          sessionId: "sess-w5g",
          jumpButton: true,
          promptAuthor: undefined,
          sinceKey: "sess-w5g",
          sinceRow: rows[1],
          latestShown: false,
          sends: 0,
          toLatest: () => {
            toLatestCalls += 1;
          },
          left: () => {},
        });
        return null;
      }

      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      await act(async () => {
        root.render(<Harness />);
      });
      await act(async () => {
        latestApi?.pressUp();
      });
      expect(latestApi?.jumpBackHeld).toBe(true);

      // Park tab: Escape must be ignored while hidden.
      setHidden(env.dom.window.document as unknown as Document, true);
      await act(async () => {
        env.dom.window.dispatchEvent(new env.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      });
      expect(toLatestCalls).toBe(0);

      // Reveal tab: Escape triggers jump-back to latest.
      setHidden(env.dom.window.document as unknown as Document, false);
      await act(async () => {
        env.dom.window.dispatchEvent(new env.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      });
      expect(toLatestCalls).toBe(1);

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      resetUnread?.();
      env.dom.window.localStorage.clear();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("computerStatus, gitWrite, and subsessionCalls preserve exact output shapes without spread/split regressions", async () => {
    const env = setupDom();
    try {
      const [
        { computerStatusOf, sizeRow, statusChipText, statusLine },
        { commitParams, pushParams, readCommitDone, readPushDone, readWriteFailure },
        { subsessionCall },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/auto/computerStatus"),
          import("../src/agent-session/acpmux/changes/gitWrite"),
          import("../src/agent-session/acpmux/conversation/subsessionCalls"),
        ]),
      );

      // computerStatus
      const parsed = computerStatusOf({
        session_id: "s1",
        home: "cloud",
        phase: "move_failed",
        phase_since_ms: 1000,
        move: { direction: "to_cloud", cancellable: false, failure: "network_dropped" },
        shape: { vcpu: 4, memory_gib: 8 },
        size: { mode: "auto" },
        sleep: { mode: "keep_awake", until_ms: 5000 },
        why: { at_ms: 2000, reason: "grew_for_memory", command: "cargo test" },
      });
      expect(parsed).toEqual({
        session_id: "s1",
        home: "cloud",
        phase: "move_failed",
        phase_since_ms: 1000,
        move: { direction: "to_cloud", cancellable: false, failure: "network_dropped" },
        shape: { vcpu: 4, memory_gib: 8 },
        size: { mode: "auto" },
        sleep: { mode: "keep_awake", until_ms: 5000 },
        why: { at_ms: 2000, reason: "grew_for_memory", command: "cargo test" },
      });
      expect(computerStatusOf({ session_id: "s1", home: "mars", phase: "running" })).toBeUndefined();
      const t = (key: string) => key;
      const line = statusLine(parsed!, 4000, t as never)!;
      expect(statusChipText(line)).toBe("computer.status.moveFailed");
      expect(statusChipText({ text: "Single", actions: [] })).toBe("Single");
      expect(sizeRow(parsed!, t as never)).toEqual({ auto: true, pinned: false, note: "computer.size.now" });

      // gitWrite
      expect(commitParams("feat: hi", "staged", undefined, true)).toEqual({ message: "feat: hi" });
      expect(commitParams("feat: hi", "all", "abc1234", true, "sess-1")).toEqual({
        session_id: "sess-1",
        message: "feat: hi",
        all: true,
        include_untracked: true,
        expected_head: "abc1234",
      });
      expect(pushParams("abc1234")).toEqual({ expected_head: "abc1234" });
      expect(
        readWriteFailure({ code: "operation.failed", details: { reason: "hook_failed", extra: { output: "err" } } }),
      ).toEqual({
        kind: "refused",
        reason: "hook_failed",
        output: "err",
      });
      expect(readWriteFailure({ code: "native.timed_out" })).toEqual({ kind: "uncertain" });
      expect(readWriteFailure({})).toEqual({ kind: "notSent" });
      expect(
        readCommitDone({ value: { commit: "deadbeef", summary: "ok", files_changed: 3 }, replayed: true }),
      ).toEqual({ commit: "deadbeef", summary: "ok", filesChanged: 3, replayed: true });
      expect(
        readPushDone({ value: { upstream: "origin/main", up_to_date: false, created_upstream: true }, replayed: true }),
      ).toEqual({ upstream: "origin/main", upToDate: false, createdUpstream: true, replayed: true });

      // subsessionCalls
      const runningStart = subsessionCall(
        { name: "mcp__cmux__subsessions_start_session", status: "in_progress" } as never,
        {
          server: "cmux",
          tool: "subsessions_start_session",
          args: { name: "worker", prompt: "do work", model: "sonnet", harness: "claude" },
        },
      );
      expect(runningStart).toEqual({
        tool: "start",
        running: true,
        name: "worker",
        prompt: "do work",
        model: "sonnet",
        harness: "claude",
      });

      const queuedSend = subsessionCall(
        {
          name: "mcp__cmux__subsessions_send_message",
          status: "completed",
          output: JSON.stringify({ structuredContent: { delivery: "queued", position: 2 } }),
        } as never,
        { server: "cmux", tool: "subsessions_send_message", args: { sessionId: "sub-1", text: "ping" } },
      );
      expect(queuedSend).toEqual({
        tool: "send",
        running: false,
        sessionId: "sub-1",
        text: "ping",
        delivery: { kind: "queued", position: 2 },
      });

      const emptyList = subsessionCall(
        {
          name: "mcp__cmux__subsessions_list_sessions",
          status: "completed",
          output: "None of your sub-sessions is running.",
        } as never,
        { server: "cmux", tool: "subsessions_list_sessions", args: {} },
      );
      expect(emptyList).toEqual({ tool: "list", running: false, timedOut: false, sessions: [] });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
