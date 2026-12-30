import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { AnnotationList } from "../src/agent-session/acpmux/annotations/AnnotationChip";
import { TaskManagerPage } from "../src/pages/task-manager/TaskManagerPage";
import { createStrings } from "../src/pages/shared/i18n";
import tmStrings from "../src/pages/task-manager/generated/strings.json";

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
    "KeyboardEvent",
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
    KeyboardEvent: dom.window.KeyboardEvent,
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

describe("Wave 73 hidden-tab guards", () => {
  test("AnnotationList skips anchor getBoundingClientRect while hidden and places once visible", async () => {
    const doc = installDom();
    const anchor = doc.createElement("button");
    let rectReads = 0;
    anchor.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 200,
        bottom: 224,
        left: 100,
        right: 180,
        width: 80,
        height: 24,
        x: 100,
        y: 200,
        toJSON: () => ({}),
      } as DOMRect;
    };
    doc.body.appendChild(anchor);
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    setHidden(doc, true);
    await act(async () => {
      root!.render(
        <AnnotationList
          anchor={anchor}
          annotations={[
            {
              id: "ann-1",
              quote: "Selected text",
              annotation: "Comment",
              source: "assistant",
              messageId: "m1",
              start: 0,
              end: 5,
            } as unknown as Parameters<typeof AnnotationList>[0]["annotations"][number],
          ]}
          editable={false}
          onEnter={() => {}}
          onLeave={() => {}}
          onGo={() => {}}
          onEdit={() => {}}
          onDelete={() => {}}
        />,
      );
    });
    expect(rectReads).toBe(0);
    const popover = doc.querySelector<HTMLElement>(".cv-annotation-list")!;
    expect(popover).not.toBeNull();
    expect(popover.style.visibility).toBe("hidden");

    await act(async () => {
      dispatchVisibility(doc, false);
    });
    expect(rectReads).toBe(1);
    expect(popover.style.visibility).not.toBe("hidden");
  });

  test("TaskManagerPage skips scrollIntoView on ArrowDown while page is hidden", async () => {
    const doc = installDom();
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    const rows = [
      { id: "r1", kind: "app", name: "App", cpu: 1, memory: 100, pid: 10, killable: false },
      { id: "r2", kind: "process", name: "Worker", cpu: 2, memory: 200, pid: 20, killable: true },
    ];
    let selected: string | null = "r1";
    const store = {
      select: (id: string | null) => {
        selected = id;
      },
      kill: () => {},
      sort: () => {},
      filter: () => {},
      setGroup: () => {},
    } as unknown as Parameters<typeof TaskManagerPage>[0]["store"];
    const state = {
      snapshot: { rows, totalCpu: 3, totalMemory: 300, updatedAt: Date.now() },
      rows,
      selected,
      sort: { column: "memory", direction: "desc" },
      query: "",
      group: "all",
    } as unknown as Parameters<typeof TaskManagerPage>[0]["state"];
    const strings = createStrings(tmStrings, ["en"]);

    await act(async () => {
      root!.render(<TaskManagerPage store={store} state={state} strings={strings} />);
    });

    const table = host.querySelector<HTMLTableElement>("table")!;
    const secondRow = host.querySelector<HTMLTableRowElement>('tr[data-row-id="r2"]')!;
    expect(table).not.toBeNull();
    expect(secondRow).not.toBeNull();

    let scrolls = 0;
    secondRow.scrollIntoView = () => {
      scrolls += 1;
    };

    setHidden(doc, true);
    await act(async () => {
      table.dispatchEvent(
        new doc.defaultView!.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }),
      );
    });
    expect(selected).toBe("r2");
    expect(scrolls).toBe(0);

    setHidden(doc, false);
    await act(async () => {
      table.dispatchEvent(
        new doc.defaultView!.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }),
      );
    });
    expect(scrolls).toBe(1);
  });
});
