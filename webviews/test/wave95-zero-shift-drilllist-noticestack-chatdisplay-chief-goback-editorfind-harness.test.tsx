// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { GoBack } from "../src/pages/changelog/GoBack";
import { EditorFindBar } from "../src/pages/editor/EditorFindBar";
import { EditorFind, type FindTarget } from "../src/pages/editor/editorFind";
import { DrillList } from "../src/ui/DrillList";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM;
let activeRoot: Root | null = null;

function setDocumentHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "hidden", { configurable: true, value: hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

beforeAll(() => {
  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    DocumentFragment: dom.window.DocumentFragment,
    ShadowRoot: dom.window.ShadowRoot,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, val] of Object.entries(globals)) {
    saved.set(key, scope[key]);
    Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
  }
});

afterEach(async () => {
  setDocumentHidden(dom.window.document, false);
  if (activeRoot) {
    const r = activeRoot;
    activeRoot = null;
    act(() => r.unmount());
    await settleReact();
  }
  const mount = dom.window.document.getElementById("root");
  if (mount) mount.innerHTML = "";
});

afterAll(() => {
  for (const [key, val] of saved) {
    if (val !== undefined) Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
    else delete scope[key];
  }
  dom.window.close();
});

describe("Wave 95: zero-shift pre-paint sync and hidden-tab guards", () => {
  test("DrillList defers highlight scrollIntoViewRef while hidden and scrolls on visible return", () => {
    const doc = dom.window.document;
    const mount = doc.getElementById("root")!;
    activeRoot = createRoot(mount);

    const sections = [
      {
        id: "folders",
        label: "Folders",
        items: [
          { id: "a", name: "Alpha" },
          { id: "b", name: "Beta" },
          { id: "c", name: "Gamma" },
        ],
      },
    ];
    const renderList = (highlight: number) => (
      <DrillList
        sections={sections}
        getKey={(item) => item.id}
        renderItem={(item) => <span>{item.name}</span>}
        highlight={highlight}
        onHighlight={() => {}}
        onActivate={() => {}}
        onEnter={() => {}}
        onUp={() => {}}
        onChoose={() => {}}
        onCancel={() => {}}
        query=""
        onQueryChange={() => {}}
        label="Filter"
        listLabel="Items"
      />
    );

    act(() => {
      activeRoot!.render(renderList(0));
    });

    const listbox = mount.querySelector<HTMLElement>('[role="listbox"]')!;
    expect(listbox).not.toBeNull();
    let rectReads = 0;
    listbox.scrollTop = 0;
    listbox.getBoundingClientRect = () => {
      rectReads += 1;
      return { top: 0, bottom: 100, left: 0, right: 200, width: 200, height: 100, x: 0, y: 0, toJSON() {} };
    };
    const options = mount.querySelectorAll<HTMLElement>('[role="option"]');
    const target = options[2]!;
    target.getBoundingClientRect = () => {
      rectReads += 1;
      return { top: 140, bottom: 180, left: 0, right: 200, width: 200, height: 40, x: 0, y: 140, toJSON() {} };
    };

    setDocumentHidden(doc, true);
    act(() => {
      activeRoot!.render(renderList(2));
    });
    expect(rectReads).toBe(0);
    expect(listbox.scrollTop).toBe(0);

    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(rectReads).toBeGreaterThan(0);
    expect(listbox.scrollTop).toBe(80);
  });

  test("EditorFindBar defers focus/select while hidden and focuses pre-paint when visible", () => {
    const doc = dom.window.document;
    const mount = doc.getElementById("root")!;
    activeRoot = createRoot(mount);

    const target: FindTarget = {
      findMatches: () => [],
      caret: () => ({ lineNumber: 1, column: 1 }),
      selectedText: () => "needle",
      show: () => {},
      focus: () => {},
    };
    const find = new EditorFind();
    find.attach(target);
    const strings = { language: "en", t: (key: string) => key, format: (key: string) => key };

    setDocumentHidden(doc, true);
    find.show();
    act(() => {
      activeRoot!.render(<EditorFindBar find={find} strings={strings} />);
    });
    const input = mount.querySelector<HTMLInputElement>("input")!;
    expect(input).not.toBeNull();
    let focusCount = 0;
    let selectCount = 0;
    const origFocus = input.focus.bind(input);
    const origSelect = input.select.bind(input);
    input.focus = () => {
      focusCount += 1;
      origFocus();
    };
    input.select = () => {
      selectCount += 1;
      origSelect();
    };
    // Trigger another open while still hidden: must not focus or select while hidden.
    act(() => {
      find.show();
    });
    expect(focusCount).toBe(0);
    expect(selectCount).toBe(0);

    // Restoring visibility replays focus & select immediately.
    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(focusCount).toBe(1);
    expect(selectCount).toBe(1);

    // While visible, triggering open focuses & selects pre-paint in flushSync.
    flushSync(() => {
      find.show();
    });
    expect(focusCount).toBe(2);
    expect(selectCount).toBe(2);
  });

  test("GoBack preserves going state when running stays false and resets synchronously when running ends", () => {
    const doc = dom.window.document;
    const mount = doc.getElementById("root")!;
    activeRoot = createRoot(mount);
    const strings = { language: "en", t: (key: string) => key, format: (key: string) => key };
    const goBack = {
      build: "101",
      label: "nightly 101",
      title: "Previous build",
      date: "2026-12-28",
      version: "2.0.0-nightly.101",
      installed: false,
      kept: true,
      switchable: true,
    };
    const actions = {
      openChangelog: () => {},
      goBack: () => new Promise<string | null>(() => {}),
    };

    act(() => {
      activeRoot!.render(<GoBack goBack={goBack} running={false} strings={strings} actions={actions} />);
    });
    const button = mount.querySelector<HTMLButtonElement>("button")!;
    expect(button.disabled).toBe(false);

    // Clicking Go back while running stays false must stay disabled ("going") until host reports running->false.
    act(() => {
      button.click();
    });
    expect(button.disabled).toBe(true);

    // Host marks running=true, then running=false (quit refused): button re-enables synchronously in flushSync.
    act(() => {
      activeRoot!.render(<GoBack goBack={goBack} running={true} strings={strings} actions={actions} />);
    });
    expect(button.disabled).toBe(true);

    flushSync(() => {
      activeRoot!.render(<GoBack goBack={goBack} running={false} strings={strings} actions={actions} />);
    });
    expect(button.disabled).toBe(false);
  });
});
