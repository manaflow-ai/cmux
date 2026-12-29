import { afterEach, beforeEach, describe, expect, mock, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { DiffItem } from "../src/diff-stream";
import { HunkHoverActions, type HunkHoverHandle } from "../src/diff-viewer/RevertControls";
import { chatContentOverflow } from "../src/agent-session/acpmux/session-info/sessionInfoModel";
import { SessionInfoPanel } from "../src/agent-session/acpmux/session-info/SessionInfo";
import { ChiefPage } from "../src/pages/home-channels/ChiefPage";
import type { ChiefEditorService } from "../src/pages/home-channels/chiefEditing";
import { createStrings } from "../src/pages/shared/i18n";
import table from "../src/pages/home-channels/generated/strings.json";

describe("Wave 67 hidden-tab guards", () => {
  let dom: JSDOM;
  let roots: Root[] = [];
  const savedGlobals: Array<[string, PropertyDescriptor | undefined]> = [];

  const installGlobal = (name: string, value: unknown) => {
    savedGlobals.push([name, Object.getOwnPropertyDescriptor(globalThis, name)]);
    Object.defineProperty(globalThis, name, {
      configurable: true,
      writable: true,
      value,
    });
  };

  const setPageHidden = (hidden: boolean) => {
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "1");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
  };

  const flushMutations = async () => {
    await act(async () => {
      await Promise.resolve();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  };

  const createHost = () => {
    const host = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);
    roots.push(root);
    return { host, root };
  };

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    for (const key of [
      "window",
      "document",
      "navigator",
      "HTMLElement",
      "HTMLInputElement",
      "HTMLTextAreaElement",
      "HTMLSelectElement",
      "Element",
      "Node",
      "MutationObserver",
      "Event",
      "MouseEvent",
      "KeyboardEvent",
      "requestAnimationFrame",
      "cancelAnimationFrame",
    ]) {
      installGlobal(key, (dom.window as unknown as Record<string, unknown>)[key]);
    }
    installGlobal("getComputedStyle", dom.window.getComputedStyle.bind(dom.window));
    roots = [];
  });

  afterEach(async () => {
    for (const root of roots) {
      await act(async () => {
        root.unmount();
      });
    }
    roots = [];
    for (let i = savedGlobals.length - 1; i >= 0; i -= 1) {
      const [name, desc] = savedGlobals[i]!;
      if (desc) Object.defineProperty(globalThis, name, desc);
      else delete (globalThis as Record<string, unknown>)[name];
    }
    savedGlobals.length = 0;
    dom.window.close();
  });

  test("chatContentOverflow returns 0 without reading layout while page is hidden", () => {
    const shell = dom.window.document.createElement("div");
    const main = dom.window.document.createElement("div");
    main.className = "acpmux-main";
    const block = dom.window.document.createElement("div");
    block.className = "acpmux-row";
    main.appendChild(block);
    shell.appendChild(main);
    dom.window.document.body.appendChild(shell);

    let shellReads = 0;
    let blockReads = 0;
    shell.getBoundingClientRect = () => {
      shellReads += 1;
      return {
        left: 0,
        top: 0,
        right: 900,
        bottom: 600,
        width: 900,
        height: 600,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    block.getBoundingClientRect = () => {
      blockReads += 1;
      return {
        left: 50,
        top: 40,
        right: 850,
        bottom: 120,
        width: 800,
        height: 80,
        x: 50,
        y: 40,
        toJSON: () => ({}),
      } as DOMRect;
    };

    setPageHidden(true);
    expect(chatContentOverflow(shell, 500)).toBe(0);
    expect(shellReads).toBe(0);
    expect(blockReads).toBe(0);

    setPageHidden(false);
    expect(chatContentOverflow(shell, 500)).toBeGreaterThan(0);
    expect(shellReads).toBe(1);
    expect(blockReads).toBe(1);
  });

  test("HunkHoverActions skips hidden enter layout reads and hides toolbar when page hides", async () => {
    const viewerEl = dom.window.document.createElement("div");
    const lineEl = dom.window.document.createElement("div");
    viewerEl.appendChild(lineEl);
    dom.window.document.body.appendChild(viewerEl);

    let viewerReads = 0;
    viewerEl.getBoundingClientRect = () => {
      viewerReads += 1;
      return {
        left: 0,
        top: 0,
        right: 700,
        bottom: 500,
        width: 700,
        height: 500,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    lineEl.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 100,
        right: 700,
        bottom: 120,
        width: 700,
        height: 20,
        x: 0,
        y: 100,
        toJSON: () => ({}),
      }) as DOMRect;

    const handle = createRef<HunkHoverHandle>();
    const viewerRef = { current: viewerEl };
    const item = {
      id: "file-1",
      fileDiff: {
        hunks: [
          {
            additionStart: 1,
            additionCount: 3,
            deletionStart: 1,
            deletionCount: 1,
            hunkContent: [{ type: "change", additions: ["a"], deletions: ["b"] }],
          },
        ],
      },
    } as unknown as DiffItem;

    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <HunkHoverActions
          handle={handle}
          viewer={viewerRef}
          actionsFor={() => ({ revert: { label: "Revert", run: () => {} }, stage: { label: "Stage", run: () => {} } })}
          busy={false}
          label={(k) => k}
        />,
      );
    });

    // Hidden enter skips layout reads and does not show toolbar.
    setPageHidden(true);
    await act(async () => {
      handle.current!.enter(
        { lineType: "change-addition", annotationSide: "additions", lineNumber: 1, lineElement: lineEl },
        item,
      );
    });
    expect(viewerReads).toBe(0);
    expect(host.querySelector('[role="toolbar"]')).toBeNull();

    // Visible enter shows toolbar; hiding page dismisses it cleanly.
    setPageHidden(false);
    await act(async () => {
      handle.current!.enter(
        { lineType: "change-addition", annotationSide: "additions", lineNumber: 1, lineElement: lineEl },
        item,
      );
    });
    expect(viewerReads).toBeGreaterThan(0);
    expect(host.querySelector('[role="toolbar"]')).not.toBeNull();

    setPageHidden(true);
    await flushMutations();
    expect(host.querySelector('[role="toolbar"]')).toBeNull();
  });

  test("SessionInfoPanel ignores hidden resize start, cancels drag on hide, and defers footSettled rAF", async () => {
    const rafs: FrameRequestCallback[] = [];
    let rafId = 0;
    installGlobal("requestAnimationFrame", (cb: FrameRequestCallback) => {
      rafs.push(cb);
      return ++rafId;
    });
    installGlobal("cancelAnimationFrame", () => {});

    setPageHidden(true);
    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <SessionInfoPanel width={320} placement="overlay" foot={80}>
          <div className="acpmux-session-info__body" />
        </SessionInfoPanel>,
      );
    });
    await flushMutations();

    // footSettled rAF is deferred while hidden.
    expect(rafs.length).toBe(0);

    const aside = host.querySelector<HTMLElement>("aside")!;
    const handle = host.querySelector<HTMLElement>(".acpmux-session-info__resize")!;
    let asideReads = 0;
    aside.getBoundingClientRect = () => {
      asideReads += 1;
      return {
        left: 480,
        top: 0,
        right: 800,
        bottom: 600,
        width: 320,
        height: 600,
        x: 480,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const PE = (dom.window as unknown as { PointerEvent?: typeof PointerEvent }).PointerEvent ?? dom.window.MouseEvent;

    // Hidden pointerdown does not read layout or enter resizing state.
    await act(async () => {
      handle.dispatchEvent(new PE("pointerdown", { bubbles: true, button: 0, clientX: 480 }));
    });
    expect(asideReads).toBe(0);
    expect(aside.hasAttribute("data-resizing")).toBe(false);

    // Becoming visible schedules footSettled rAF and allows drag start; hiding mid-drag cancels it.
    setPageHidden(false);
    await flushMutations();
    expect(rafs.length).toBeGreaterThan(0);

    await act(async () => {
      handle.dispatchEvent(new PE("pointerdown", { bubbles: true, button: 0, clientX: 480 }));
    });
    expect(asideReads).toBe(1);
    expect(aside.hasAttribute("data-resizing")).toBe(true);

    setPageHidden(true);
    await flushMutations();
    expect(aside.hasAttribute("data-resizing")).toBe(false);
  });

  test("ChiefPage ResizableTextarea skips hidden drag start and cancels active drag on hide", async () => {
    const strings = createStrings(table, ["en"]);
    const service: ChiefEditorService = {
      grants: true,
      create: mock(async () => true),
      update: mock(async () => true),
      close: mock(() => {}),
      history: mock(async () => []),
      undo: mock(async () => undefined),
      backends: mock(async () => []),
      harnessIds: mock(async () => []),
      addBackend: mock(async () => "byo-1"),
      checkBackend: mock(async () => ({ ok: true, id: "byo-1", steps: [] })),
    };

    const { host, root } = createHost();
    await act(async () => {
      root.render(<ChiefPage service={service} strings={strings} />);
    });
    await flushMutations();

    const resizer = host.querySelector<HTMLSpanElement>(".ce-textarea-resizer")!;
    const textarea = host.querySelector<HTMLTextAreaElement>(".ce-textarea-wrap textarea")!;
    expect(resizer).not.toBeNull();
    expect(textarea).not.toBeNull();

    let taReads = 0;
    textarea.getBoundingClientRect = () => {
      taReads += 1;
      return {
        left: 0,
        top: 0,
        right: 400,
        bottom: 120,
        width: 400,
        height: 120,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    resizer.setPointerCapture = () => {};
    resizer.hasPointerCapture = () => false;
    resizer.releasePointerCapture = () => {};

    const PE = (dom.window as unknown as { PointerEvent?: typeof PointerEvent }).PointerEvent ?? dom.window.MouseEvent;

    // Hidden pointerdown skips textarea layout read and does not start resize.
    setPageHidden(true);
    await flushMutations();
    await act(async () => {
      resizer.dispatchEvent(new PE("pointerdown", { bubbles: true, button: 0, clientY: 120 }));
    });
    expect(taReads).toBe(0);
    expect(resizer.hasAttribute("data-resizing")).toBe(false);

    // Visible pointerdown starts resize; hiding cancels it cleanly and restores cursor.
    setPageHidden(false);
    await flushMutations();
    await act(async () => {
      resizer.dispatchEvent(new PE("pointerdown", { bubbles: true, button: 0, clientY: 120 }));
    });
    expect(taReads).toBe(1);
    expect(resizer.hasAttribute("data-resizing")).toBe(true);
    expect(dom.window.document.documentElement.style.cursor).toBe("ns-resize");

    setPageHidden(true);
    await flushMutations();
    expect(resizer.hasAttribute("data-resizing")).toBe(false);
    expect(dom.window.document.documentElement.style.cursor).toBe("");
  });
});
