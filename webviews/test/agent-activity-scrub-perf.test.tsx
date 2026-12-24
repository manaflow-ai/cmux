// Differential and render-isolation regression tests for Agent Activity scrubbing across Split,
// Timeline, and Grid views (memoized SessionSidebar, DetailHeader, EventList/EventRow, Filmstrip/
// FilmstripItem, Timeline/Grid + O(1) selectedSession / cached frameEvents).
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useCallback, useState } from "react";
import type { Root } from "react-dom/client";
import type { ActivityEvent, ActivitySession, ActivityState } from "../src/agent-activity/model";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "KeyboardEvent",
  "IntersectionObserver",
  "HTMLButtonElement",
  "DocumentFragment",
  "SVGElement",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "PointerEvent",
  "FocusEvent",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;
let domWindow: JSDOM["window"];

class NothingInView {
  observe() {}
  disconnect() {}
}

beforeAll(() => {
  const dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  domWindow = dom.window;
  Object.assign(scope, {
    window: domWindow,
    document: domWindow.document,
    navigator: domWindow.navigator,
    HTMLElement: domWindow.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: domWindow.Node,
    Element: domWindow.Element,
    KeyboardEvent: domWindow.KeyboardEvent,
    IntersectionObserver: NothingInView,
    HTMLButtonElement: domWindow.HTMLButtonElement,
    DocumentFragment: domWindow.DocumentFragment,
    SVGElement: domWindow.SVGElement,
    getComputedStyle: domWindow.getComputedStyle.bind(domWindow),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 0;
    },
    cancelAnimationFrame: () => undefined,
    PointerEvent: domWindow.MouseEvent,
    FocusEvent: domWindow.FocusEvent,
    localStorage: domWindow.localStorage,
  });
  host = domWindow.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { scope });
});

function buildFixture(sessionCount: number, eventCount: number): ActivityState {
  const { initialActivityState, reduceActivity } =
    require("../src/agent-activity/model") as typeof import("../src/agent-activity/model");
  let state = initialActivityState();
  for (let m = 0; m < 4; m += 1) {
    const machine = `m${m}`;
    const sessions: ActivitySession[] = Array.from({ length: sessionCount / 4 }, (_, i) => ({
      id: `${machine}-s${i}`,
      machine,
      machineName: `Machine ${m}`,
      label: `Session ${m}-${i}`,
      agentKind: "claude",
      agentName: `Agent ${i}`,
      attribution: "",
      colorHex: "#4a90e2",
      targetApps: [],
      status: "active",
      startedAt: i,
      lastActionAt: 1000 - i,
      acts: eventCount,
      observes: 0,
      errors: 0,
      foregroundOnly: false,
    }));
    state = reduceActivity(state, { type: "sessions", machine, sessions });
  }
  const events: ActivityEvent[] = Array.from({ length: eventCount }, (_, seq) => ({
    seq,
    time: 1_700_000_000_000 + seq * 1000,
    kind: seq % 2 === 0 ? "act" : "observe",
    tool: seq % 2 === 0 ? "left_click" : "get_window_state",
    ok: seq % 7 !== 0,
    ...(seq % 2 === 0 ? { afterFrame: { blob: `blob-${seq}`, width: 800, height: 600 } } : {}),
  }));
  state = reduceActivity(state, { type: "events", session: "m0-s0", events });
  state = reduceActivity(state, {
    type: "events",
    session: "m0-s1",
    events: [{ seq: 0, time: 1_700_000_000_000, kind: "act", tool: "screenshot", ok: true }],
  });
  return reduceActivity(state, { type: "select", id: "m0-s0" });
}

describe("Agent Activity scrub parity and memoization isolation", () => {
  test("Split scrubbing updates viewer, filmstrip, and event list accurately while preserving session sidebar DOM", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ActivityView } = await importWithDom(() => import("../src/agent-activity/view"));
    const { groups, reduceActivity } = await import("../src/agent-activity/model");

    const loadFrame = () => Promise.resolve("data:image/png;base64,AA==");
    let send: (action: any) => void = () => undefined;

    function Harness({ initial }: { initial: ActivityState }) {
      const [state, setState] = useState(initial);
      const dispatch = useCallback((action: any) => setState((current) => reduceActivity(current, action)), []);
      send = dispatch;
      return <ActivityView state={state} dispatch={dispatch} groups={groups(state)} loadFrame={loadFrame} />;
    }

    root = createRoot(host);
    await act(async () => root!.render(<Harness initial={buildFixture(80, 40)} />));

    const sessionButtonsBefore = [...host.querySelectorAll<HTMLButtonElement>(".session")];
    expect(sessionButtonsBefore.length).toBe(80);
    expect(host.querySelector(".viewer-position")?.textContent).toBe("20 of 20");
    expect(host.querySelectorAll(".events button[aria-current=true]").length).toBe(1);
    expect(host.querySelectorAll(".filmstrip button[aria-current=true]").length).toBe(1);

    // Scrub to frame at seq=10 (index 5 -> "6 of 20")
    await act(async () => send({ type: "scrub", seq: 10 }));
    expect(host.querySelector(".viewer-position")?.textContent).toBe("6 of 20");
    expect(host.querySelector(".filmstrip button[aria-current=true]")?.getAttribute("data-at")).toBe("5");

    // Scrub to non-frame event seq=11 -> stays on frame at seq=10 (index 5 -> "6 of 20")
    await act(async () => send({ type: "scrub", seq: 11 }));
    expect(host.querySelector(".viewer-position")?.textContent).toBe("6 of 20");
    expect(host.querySelector(".filmstrip button[aria-current=true]")?.getAttribute("data-at")).toBe("5");

    // Scrub to first frame seq=0 (index 0 -> "1 of 20")
    await act(async () => send({ type: "scrub", seq: 0 }));
    expect(host.querySelector(".viewer-position")?.textContent).toBe("1 of 20");
    expect(host.querySelector(".filmstrip button[aria-current=true]")?.getAttribute("data-at")).toBe("0");

    // Every sidebar session button kept its exact DOM identity across scrubs
    const sessionButtonsAfter = [...host.querySelectorAll<HTMLButtonElement>(".session")];
    expect(sessionButtonsAfter).toEqual(sessionButtonsBefore);

    // Selecting another session updates header and event list cleanly
    await act(async () => send({ type: "select", id: "m0-s1" }));
    expect(host.querySelector(".detail header strong")?.textContent).toBe("Session 0-1");
    expect(host.querySelectorAll(".events .event").length).toBe(1);
  });

  test("Timeline and Grid FrameDialog scrubbing works with memoized background layouts", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ActivityView } = await importWithDom(() => import("../src/agent-activity/view"));
    const { groups, reduceActivity } = await import("../src/agent-activity/model");

    const loadFrame = () => Promise.resolve("data:image/png;base64,AA==");
    let send: (action: any) => void = () => undefined;

    function Harness({ initial }: { initial: ActivityState }) {
      const [state, setState] = useState(initial);
      const dispatch = useCallback((action: any) => setState((current) => reduceActivity(current, action)), []);
      send = dispatch;
      return <ActivityView state={state} dispatch={dispatch} groups={groups(state)} loadFrame={loadFrame} />;
    }

    const base = buildFixture(16, 10);
    for (const layout of ["timeline", "grid"] as const) {
      root = createRoot(host);
      await act(async () => root!.render(<Harness initial={{ ...base, layout }} />));

      await act(async () => send({ type: "open", id: "m0-s0", seq: 4 }));
      expect(domWindow.document.querySelector(".activity-viewer-dialog .viewer-position")?.textContent).toBe("3 of 5");

      // Scrub via keyboard arrow in FrameDialog
      await act(async () => {
        domWindow.dispatchEvent(new domWindow.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }));
      });
      expect(domWindow.document.querySelector(".activity-viewer-dialog .viewer-position")?.textContent).toBe("4 of 5");

      // Close dialog via Close button
      const closeBtn = domWindow.document.querySelector<HTMLButtonElement>(
        ".activity-viewer-dialog .viewer-bar button:last-of-type",
      );
      expect(closeBtn).not.toBeNull();
      await act(async () => closeBtn!.click());
      expect(domWindow.document.querySelector(".activity-viewer-dialog")).toBeNull();

      act(() => root?.unmount());
      root = undefined;
      host.innerHTML = "";
    }
  });
});
