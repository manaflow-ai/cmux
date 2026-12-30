// l10n-allow-file: test fixture labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { PaletteMenu } from "../src/agent-session/acpmux/PaletteMenu";
import { ViewerSendDock } from "../src/annotations/ViewerSendDock";
import { SceneRenderer } from "../src/apps/scene/SceneRenderer";
import { SceneStore } from "../src/apps/scene/store";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM;
let activeRoot: Root | null = null;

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

describe("Wave 94: zero-shift pre-paint state sync across PaletteMenu, ViewerSendDock, and SceneRenderer", () => {
  test("PaletteMenu clamps active index synchronously during render when choices shrink", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const fullSections = [
      {
        title: "Actions",
        choices: [
          { id: "c1", name: "One" },
          { id: "c2", name: "Two" },
          { id: "c3", name: "Three" },
        ],
      },
    ];
    act(() => {
      activeRoot!.render(<PaletteMenu label="Actions" button="+" sections={fullSections} />);
    });
    const trigger = mount.querySelector<HTMLButtonElement>(".acpmux-picker-button")!;
    act(() => {
      trigger.click();
    });
    const search = mount.querySelector<HTMLInputElement>("input")!;
    expect(search).not.toBeNull();

    // Move active highlight to index 2 via ArrowDown twice.
    act(() => {
      search.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
      search.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
    });
    const activeBefore = mount.querySelector('[aria-selected="true"]');
    expect(activeBefore?.textContent).toContain("Three");

    // Shrink choices to 1 item via flushSync: active index must clamp to 0 in the SAME commit (pre-paint).
    const shrunkSections = [{ title: "Actions", choices: [{ id: "c1", name: "One" }] }];
    flushSync(() => {
      activeRoot!.render(<PaletteMenu label="Actions" button="+" sections={shrunkSections} />);
    });
    const activeAfter = mount.querySelector('[aria-selected="true"]');
    expect(activeAfter?.textContent).toContain("One");
  });

  test("ViewerSendDock shows failed notice synchronously during render when failedTick increments", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const labels = {
      send: "Send",
      sendTo: "Send to",
      count: (n: number) => `${n} annotations`,
      move: "Move",
      failed: "Send failed",
    };

    act(() => {
      activeRoot!.render(
        <ViewerSendDock
          count={2}
          labels={labels}
          loadTargets={async () => null}
          send={async () => true}
          failedTick={0}
        />,
      );
    });
    expect(mount.textContent).not.toContain("Send failed");

    // Incrementing failedTick renders the failure notice synchronously in flushSync (zero 1-frame delay).
    flushSync(() => {
      activeRoot!.render(
        <ViewerSendDock
          count={2}
          labels={labels}
          loadTargets={async () => null}
          send={async () => true}
          failedTick={1}
        />,
      );
    });
    expect(mount.textContent).toContain("Send failed");
  });

  test("SceneRenderer syncs Field text, Toggle checked, and Slider value pre-paint when external props update", () => {
    const store = new SceneStore();
    store.apply([
      { op: "create", id: "root", type: "VStack" },
      { op: "create", id: "f1", type: "TextField", props: { text: "alpha", onChange: true } },
      { op: "create", id: "t1", type: "Toggle", props: { label: "Auto", value: false, onChange: true } },
      { op: "create", id: "s1", type: "Slider", props: { value: 20, min: 0, max: 100, step: 1, onChange: true } },
      { op: "children", id: "root", children: ["f1", "t1", "s1"] },
      { op: "root", id: "root" },
    ]);

    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(<SceneRenderer store={store} dispatch={() => {}} autofocus={false} />);
    });

    const field = mount.querySelector<HTMLInputElement>("input.cmux-app-scene-field")!;
    const toggle = mount.querySelector<HTMLElement>(".cmux-app-scene-switch")!;
    const slider = mount.querySelector<HTMLInputElement>("input.cmux-app-scene-slider-input")!;
    expect(field.value).toBe("alpha");
    expect(toggle.getAttribute("aria-checked")).toBe("false");
    expect(slider.value).toBe("20");

    // Push external updates and flush synchronously -> all three controls settle pre-paint in the same commit.
    flushSync(() => {
      store.apply([
        { op: "update", id: "f1", props: { text: "beta", onChange: true } },
        { op: "update", id: "t1", props: { label: "Auto", value: true, onChange: true } },
        { op: "update", id: "s1", props: { value: 75, min: 0, max: 100, step: 1, onChange: true } },
      ]);
    });
    expect(field.value).toBe("beta");
    expect(toggle.getAttribute("aria-checked")).toBe("true");
    expect(slider.value).toBe("75");
  });
});
