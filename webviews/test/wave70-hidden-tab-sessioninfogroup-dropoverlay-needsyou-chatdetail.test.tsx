import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { DragMemo, pointInside, shownForDrop } from "../src/agent-session/acpmux/composer/dropOverlayState";
import { foldPlays, setChatDetail } from "../src/agent-session/acpmux/conversation/chatDetailChoice";
import { useNeedsYou } from "../src/agent-session/acpmux/needsYou/useNeedsYou";
import { SessionInfoSectionList } from "../src/agent-session/acpmux/session-info/SessionInfoGroup";
import { useReorder } from "../src/agent-session/acpmux/session-info/sessionInfoGroupModel";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

function installDom() {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "Event",
    "MouseEvent",
    "localStorage",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  for (const key of keys) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document;
}

function setHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
}

function dispatchVisibility(doc: Document, hidden: boolean) {
  setHidden(doc, hidden);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    root = undefined;
  }
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

describe("Wave 70 hidden-tab guards", () => {
  test("dropOverlayState skips layout and visibility style checks while hidden without poisoning DragMemo", () => {
    const doc = installDom();
    const zone = doc.createElement("div");
    doc.body.appendChild(zone);

    let rectReads = 0;
    zone.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 0,
        bottom: 200,
        left: 0,
        right: 300,
        width: 300,
        height: 200,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    let checkVisCalls = 0;
    (zone as Element & { checkVisibility?: () => boolean }).checkVisibility = () => {
      checkVisCalls += 1;
      return true;
    };

    const memo = new DragMemo();
    setHidden(doc, true);
    expect(pointInside(zone, 50, 50)).toBe(false);
    expect(shownForDrop(zone)).toBe(false);
    expect(memo.inside(zone, 50, 50)).toBe(false);
    expect(memo.shown(zone)).toBe(false);
    expect(rectReads).toBe(0);
    expect(checkVisCalls).toBe(0);

    // Returning visible reads fresh geometry and visibility instead of stale hidden cache.
    setHidden(doc, false);
    expect(memo.inside(zone, 50, 50)).toBe(true);
    expect(memo.shown(zone)).toBe(true);
    expect(rectReads).toBe(1);
    expect(checkVisCalls).toBe(1);
  });

  test("chatDetailChoice avoids suspended rAF when hidden and clears switching on visibility hide", async () => {
    const doc = installDom();
    const queuedFrames = new Map<number, FrameRequestCallback>();
    let nextId = 1;
    globalThis.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextId++;
      queuedFrames.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id: number) => {
      queuedFrames.delete(id);
    };

    // Switching while hidden skips rAF and clears via timer so foldPlays() never stays stuck false.
    setHidden(doc, true);
    setChatDetail("sess-1", "verbose");
    expect(queuedFrames.size).toBe(0);
    await new Promise((resolve) => setTimeout(resolve, 10));
    expect(foldPlays()).toBe(true);

    // Switching while visible schedules rAF; hiding cancels it and restores foldPlays() immediately.
    setHidden(doc, false);
    setChatDetail("sess-1", "compact");
    expect(foldPlays()).toBe(false);
    expect(queuedFrames.size).toBe(1);

    dispatchVisibility(doc, true);
    expect(queuedFrames.size).toBe(0);
    expect(foldPlays()).toBe(true);
  });

  test("useNeedsYou skips hidden scrollIntoView and focus for held and permission cards", async () => {
    const doc = installDom();
    const heldCard = doc.createElement("div");
    heldCard.className = "cv-held";
    heldCard.setAttribute("data-held", "");
    heldCard.setAttribute("data-queued-message", "prompt-1");
    let heldScrolls = 0;
    heldCard.scrollIntoView = () => {
      heldScrolls += 1;
    };
    const permCard = doc.createElement("div");
    permCard.className = "acpmux-permission";
    let permScrolls = 0;
    permCard.scrollIntoView = () => {
      permScrolls += 1;
    };
    doc.body.appendChild(heldCard);
    doc.body.appendChild(permCard);

    let capturedActions: ReturnType<typeof useNeedsYou>["actions"] | undefined;
    function Harness() {
      const res = useNeedsYou({
        snapshot: {
          sessionId: "s1",
          sessions: [],
          asks: [],
          rows: [],
        },
        callNative: async () => undefined as never,
        sideSession: async () => undefined,
      });
      capturedActions = res.actions;
      return null;
    }

    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);
    await act(async () => {
      root!.render(<Harness />);
    });

    setHidden(doc, true);
    capturedActions!.goTo({
      id: "a1",
      kind: "held",
      sessionId: "s1",
      title: "Held",
      promptId: "prompt-1",
      answers: [],
    });
    capturedActions!.goTo({
      id: "a2",
      kind: "permission",
      sessionId: "s1",
      title: "Allow",
      answers: [],
    });
    expect(heldScrolls).toBe(0);
    expect(permScrolls).toBe(0);

    setHidden(doc, false);
    capturedActions!.goTo({
      id: "a1",
      kind: "held",
      sessionId: "s1",
      title: "Held",
      promptId: "prompt-1",
      answers: [],
    });
    capturedActions!.goTo({
      id: "a2",
      kind: "permission",
      sessionId: "s1",
      title: "Allow",
      answers: [],
    });
    expect(heldScrolls).toBe(1);
    expect(permScrolls).toBe(1);
  });

  test("SessionInfoSectionList ignores hidden drag start and skips hidden layout reads", async () => {
    const doc = installDom();
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    let startFn: ((id: "changes" | "environment", e: React.PointerEvent<HTMLElement>) => void) | undefined;
    function Section({ id }: { id: "changes" | "environment" }) {
      const reorder = useReorder();
      if (reorder && id === "changes") startFn = reorder.start;
      return <div data-test-section={id}>{id}</div>;
    }

    setHidden(doc, true);
    await act(async () => {
      root!.render(
        <SessionInfoSectionList
          sections={{
            changes: <Section id="changes" />,
            environment: <Section id="environment" />,
          }}
        />,
      );
    });

    const listEl = doc.querySelector<HTMLElement>(".acpmux-session-info-sections")!;
    expect(listEl).not.toBeNull();
    const btn = doc.createElement("button");
    doc.body.appendChild(btn);

    let prevented = false;
    await act(async () => {
      startFn?.("changes", {
        button: 0,
        clientY: 20,
        currentTarget: btn,
        preventDefault: () => {
          prevented = true;
        },
      } as unknown as React.PointerEvent<HTMLElement>);
    });
    expect(prevented).toBe(false);
    expect(listEl.hasAttribute("data-dragging")).toBe(false);
  });
});
