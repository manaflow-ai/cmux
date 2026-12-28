import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "../../test/support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const { window } = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
const dom = Object.fromEntries(
  Object.getOwnPropertyNames(window)
    .filter((key) =>
      /^(HTML|SVG|CSS|Mutation|Shadow|Document|Element|Node|Text|Event|Custom|Keyboard|Pointer|Mouse|Focus)/.test(key),
    )
    .map((key) => [key, (window as unknown as Record<string, unknown>)[key]]),
);
const globals: Record<string, unknown> = {
  ...dom,
  window,
  document: window.document,
  navigator: window.navigator,
  customElements: window.customElements,
  getComputedStyle: window.getComputedStyle.bind(window),
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
  cancelAnimationFrame: (id: number) => clearTimeout(id),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  Object.assign(scope, globals);
  const element = window.Element.prototype as unknown as Record<string, unknown>;
  element.setPointerCapture ??= () => {};
  element.releasePointerCapture ??= () => {};
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

describe("FilesSidebar resize separator keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified Arrow keys; resizes on plain ArrowLeft/ArrowRight", async () => {
    const { createRoot } = await import("react-dom/client");
    const { FilesSidebar } = await import("./FilesSidebar");
    const { defaultDiffFileFilter } = await import("../file-filter");
    const widths: number[] = [];
    const state = {
      fileFilter: defaultDiffFileFilter(),
      fileSearchOpen: false,
      fileSearchRequest: 0,
      filesVisible: true,
      filesWidth: 320,
      items: [],
      status: { loading: false, pending: false, message: "" },
      treeSource: null,
    };
    const host = window.document.createElement("div");
    window.document.body.replaceChildren(host);
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <FilesSidebar
          commentEntries={[]}
          commentLabels={{} as never}
          dispatch={(action: { type: string; width?: number }) => {
            if (action.type === "set-files-width") widths.push(action.width!);
          }}
          hasDraft={false}
          label={(key: string) => key}
          onActivateItem={() => {}}
          onSelectComment={() => {}}
          onSelectItem={() => {}}
          onToggleViewedPath={() => {}}
          selectedPath={null as never}
          state={state as never}
          treeSource={null as never}
          viewedStateOf={() => "not-viewed" as never}
          visibleItemCount={0}
        />,
      ),
    );

    const handle = window.document.getElementById("files-resize-handle");
    expect(handle).not.toBeNull();

    await act(async () => {
      for (const key of ["ArrowLeft", "ArrowRight"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        handle!.dispatchEvent(prevented);
        handle!.dispatchEvent(keyEvent(key, { isComposing: true }));
        handle!.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        handle!.dispatchEvent(keyEvent(key, { metaKey: true }));
        handle!.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        handle!.dispatchEvent(keyEvent(key, { altKey: true }));
        handle!.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
    });
    expect(widths).toEqual([]);

    const plainLeft = keyEvent("ArrowLeft");
    const plainRight = keyEvent("ArrowRight");
    await act(async () => {
      handle!.dispatchEvent(plainLeft);
      handle!.dispatchEvent(plainRight);
    });
    expect(plainLeft.defaultPrevented).toBe(true);
    expect(plainRight.defaultPrevented).toBe(true);
    expect(widths).toEqual([340, 300]);
  });
});
