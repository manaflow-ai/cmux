// l10n-allow-file: test fixtures.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../src/pages/settings/testDom";

const restore = installDom();
afterAll(() => restore());

const { thoughtLayout } = await import("../src/agent-session/acpmux/conversation/thoughtRowModel");
const { hoverCardSide } = await import("../src/agent-session/acpmux/started/sessionHoverCardModel");
const { hunkAnchorRow } = await import("../src/diff-viewer/revert");
const { tickWatch } = await import("../src/agent-session/acpmux/tickWatch");
const { ThoughtRow } = await import("../src/agent-session/acpmux/conversation/ThoughtRow");
const { SessionHoverStore } = await import("../src/agent-session/acpmux/started/sessionHover");
const { SessionHoverContext } = await import("../src/agent-session/acpmux/started/sessionHoverCardModel");
const { useSessionHover } = await import("../src/agent-session/acpmux/started/useSessionHover");
const { UiProvider } = await import("../src/ui/UiProvider");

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

afterEach(() => {
  tickWatch({ stop: true });
  dispatchVisibility(document, false);
  document.body.innerHTML = "";
});

describe("Wave 79 hidden-tab layout-read and rAF loop guards", () => {
  test("thoughtLayout skips hidden getBoundingClientRect/scrollHeight/clientHeight reads and measures when visible", () => {
    const node = document.createElement("div");
    document.body.appendChild(node);
    let reads = 0;
    node.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 0,
        bottom: 48,
        left: 0,
        right: 200,
        width: 200,
        height: 48,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    Object.defineProperty(node, "scrollHeight", {
      configurable: true,
      get: () => {
        reads += 1;
        return 120;
      },
    });
    Object.defineProperty(node, "clientHeight", { configurable: true, get: () => 40 });
    Object.defineProperty(node, "scrollWidth", { configurable: true, get: () => 200 });
    Object.defineProperty(node, "clientWidth", { configurable: true, get: () => 200 });

    dispatchVisibility(document, true);
    expect(thoughtLayout.height(node)).toBe(0);
    expect(thoughtLayout.contentHeight(node)).toBe(0);
    expect(thoughtLayout.cut(node)).toBe(false);
    expect(reads).toBe(0);

    dispatchVisibility(document, false);
    expect(thoughtLayout.height(node)).toBe(48);
    expect(thoughtLayout.contentHeight(node)).toBe(120);
    expect(thoughtLayout.cut(node)).toBe(true);
    expect(reads).toBe(3);
  });

  test("hoverCardSide returns bottom without reading layout rects while hidden and computes side when visible", () => {
    const p = document.createElement("p");
    const anchor = document.createElement("span");
    p.appendChild(anchor);
    document.body.appendChild(p);

    let reads = 0;
    p.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 0,
        bottom: 100,
        left: 0,
        right: 200,
        width: 200,
        height: 100,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    anchor.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 10,
        bottom: 30,
        left: 0,
        right: 80,
        width: 80,
        height: 20,
        x: 0,
        y: 10,
        toJSON: () => ({}),
      } as DOMRect;
    };

    dispatchVisibility(document, true);
    expect(hoverCardSide(anchor)).toBe("bottom");
    expect(reads).toBe(0);

    dispatchVisibility(document, false);
    expect(hoverCardSide(anchor)).toBe("top");
    expect(reads).toBe(2);
  });

  test("hunkAnchorRow uses DOM order without reading getBoundingClientRect while hidden and uses rects when visible", () => {
    const file = document.createElement("pre");
    const delRow = document.createElement("div");
    delRow.setAttribute("data-line-type", "change-deletion");
    delRow.setAttribute("data-line", "10");
    const addRow = document.createElement("div");
    addRow.setAttribute("data-line-type", "change-addition");
    addRow.setAttribute("data-line", "10");
    file.append(delRow, addRow);
    document.body.appendChild(file);

    let reads = 0;
    delRow.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 50,
        bottom: 70,
        left: 0,
        right: 100,
        width: 100,
        height: 20,
        x: 0,
        y: 50,
        toJSON: () => ({}),
      } as DOMRect;
    };
    addRow.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 20,
        bottom: 40,
        left: 0,
        right: 100,
        width: 100,
        height: 20,
        x: 0,
        y: 20,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const fileDiff = {
      hunks: [
        {
          deletionStart: 10,
          additionStart: 10,
          hunkContent: [{ type: "change", deletions: 1, additions: 1 }],
        },
      ],
    } as unknown as Parameters<typeof hunkAnchorRow>[1];

    dispatchVisibility(document, true);
    expect(hunkAnchorRow(delRow, fileDiff, 0)).toBe(delRow);
    expect(reads).toBe(0);

    dispatchVisibility(document, false);
    expect(hunkAnchorRow(delRow, fileDiff, 0)).toBe(addRow);
    expect(reads).toBe(2);
  });

  test("tickWatch refuses to start while hidden and stops its rAF loop on hide without reading scrollHeight", () => {
    const scroller = document.createElement("div");
    scroller.className = "acpmux-scroll";
    let scrollHeightReads = 0;
    Object.defineProperty(scroller, "scrollHeight", {
      configurable: true,
      get: () => {
        scrollHeightReads += 1;
        return 1200;
      },
    });
    document.body.appendChild(scroller);

    const frames = new Map<number, FrameRequestCallback>();
    let nextId = 0;
    const origRaf = globalThis.requestAnimationFrame;
    const origCancel = globalThis.cancelAnimationFrame;
    globalThis.requestAnimationFrame = (cb) => {
      const id = ++nextId;
      frames.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id) => {
      frames.delete(id);
    };

    try {
      dispatchVisibility(document, true);
      expect(tickWatch()).toEqual({ error: "page hidden" });
      expect(frames.size).toBe(0);

      dispatchVisibility(document, false);
      expect(tickWatch()).toEqual({ started: true });
      expect(frames.size).toBe(1);

      dispatchVisibility(document, true);
      expect(frames.size).toBe(0);
      expect(scrollHeightReads).toBe(0);
      expect(tickWatch({ stop: true })).toEqual({ error: "no watch" });
    } finally {
      globalThis.requestAnimationFrame = origRaf;
      globalThis.cancelAnimationFrame = origCancel;
    }
  });

  test("ThoughtRow defers long/tall height measurement while hidden and folds cleanly on visible return", async () => {
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);
    const origHeight = thoughtLayout.height;
    const origContentHeight = thoughtLayout.contentHeight;
    let measureCalls = 0;
    thoughtLayout.height = (node) => {
      measureCalls += 1;
      return origHeight(node) || 420;
    };
    thoughtLayout.contentHeight = (node) => {
      measureCalls += 1;
      return origContentHeight(node) || 420;
    };

    try {
      dispatchVisibility(document, true);
      await act(async () => {
        root.render(
          <ThoughtRow
            item={{ id: "t-hidden", kind: "thought", text: "A very long background reasoning block", durationMs: 2000 }}
            streaming
          />,
        );
      });
      expect(measureCalls).toBe(0);
      expect(host.querySelector(".cv-thought.is-live")).toBeNull();

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(measureCalls).toBeGreaterThan(0);
      expect(host.querySelector(".cv-thought.is-live")).not.toBeNull();
    } finally {
      thoughtLayout.height = origHeight;
      thoughtLayout.contentHeight = origContentHeight;
      await act(async () => {
        root.unmount();
      });
      host.remove();
    }
  });

  test("useSessionHover defers hover card side placement while hidden and computes side on visible return", async () => {
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);
    const store = new SessionHoverStore();
    store.set([
      {
        sessionId: "s-hover",
        title: "Background session",
        status: "done",
      } as unknown as Parameters<SessionHoverStore["set"]>[0][number],
    ]);

    let rectReads = 0;
    function Harness() {
      const { trigger, card } = useSessionHover("s-hover");
      return (
        <p
          ref={(el) => {
            if (!el) return;
            el.getBoundingClientRect = () => {
              rectReads += 1;
              return {
                top: 0,
                bottom: 120,
                left: 0,
                right: 200,
                width: 200,
                height: 120,
                x: 0,
                y: 0,
                toJSON: () => ({}),
              } as DOMRect;
            };
          }}
        >
          <button
            type="button"
            className="hover-ref"
            ref={(el) => {
              if (!el) return;
              el.getBoundingClientRect = () => {
                rectReads += 1;
                return {
                  top: 10,
                  bottom: 30,
                  left: 0,
                  right: 80,
                  width: 80,
                  height: 20,
                  x: 0,
                  y: 10,
                  toJSON: () => ({}),
                } as DOMRect;
              };
            }}
            {...trigger}
          >
            Session
          </button>
          {card}
        </p>
      );
    }

    try {
      await act(async () => {
        root.render(
          <UiProvider container={document.body}>
            <SessionHoverContext.Provider value={{ store, open: () => {} }}>
              <Harness />
            </SessionHoverContext.Provider>
          </UiProvider>,
        );
      });
      const btn = host.querySelector<HTMLButtonElement>(".hover-ref")!;
      await act(async () => {
        dispatchVisibility(document, true);
        btn.focus();
      });
      expect(rectReads).toBe(0);
      expect(document.querySelector(".acpmux-session-hover-card")).toBeNull();

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(rectReads).toBeGreaterThan(0);
      expect(document.querySelector(".acpmux-session-hover-card")).not.toBeNull();
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
    }
  });
});
