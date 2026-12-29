import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act, useRef, type KeyboardEvent as ReactKeyboardEvent } from "react";
import { installDom } from "../src/pages/settings/testDom";

const restoreDom = installDom();
afterAll(() => restoreDom());

const { createRoot } = await import("react-dom/client");
const { useOpenSide } = await import("../src/ui/openSide");
const { PageMenu, pageMenuKey } = await import("../src/pages/shared/PageMenu");
const { installNativeMenu } = await import("../src/ui/nativeMenu");
const { rowBoxes } = await import("../src/pages/settings/menuDrag");
const { renderPage, settle, click } = await import("../src/pages/settings/testing");

type Root = ReturnType<typeof createRoot>;
let root: Root | undefined;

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
  installNativeMenu(null);
  if (root) {
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    root = undefined;
  }
  setHidden(document, false);
  document.body.innerHTML = "";
});

describe("Wave 68 hidden-tab guards", () => {
  test("useOpenSide skips getBoundingClientRect while hidden and resolves side on visible return", async () => {
    let rectReads = 0;
    let latest: { open: boolean; setOpen(open: boolean): void; side: "top" | "bottom" } | undefined;

    function Harness() {
      const ref = useRef<HTMLButtonElement | null>(null);
      const api = useOpenSide(ref, "bottom", 240);
      latest = api;
      return (
        <button
          ref={(el) => {
            ref.current = el;
            if (el) {
              el.getBoundingClientRect = () => {
                rectReads += 1;
                // Near bottom of an 800px viewport: flips to "top" when measured.
                return {
                  top: 700,
                  bottom: 730,
                  left: 10,
                  right: 110,
                  width: 100,
                  height: 30,
                  x: 10,
                  y: 700,
                  toJSON: () => ({}),
                } as DOMRect;
              };
            }
          }}
          type="button"
        >
          Trigger
        </button>
      );
    }

    Object.defineProperty(window, "innerHeight", { configurable: true, value: 800 });
    const container = document.createElement("div");
    document.body.appendChild(container);
    root = createRoot(container);

    await act(async () => {
      root!.render(<Harness />);
    });

    setHidden(document, true);
    await act(async () => {
      latest!.setOpen(true);
    });
    expect(latest!.open).toBe(true);
    expect(latest!.side).toBe("bottom");
    expect(rectReads).toBe(0);

    // Becoming visible resolves the deferred side measurement once.
    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(latest!.open).toBe(true);
    expect(latest!.side).toBe("top");
    expect(rectReads).toBe(1);

    // Closing resets state without measuring.
    await act(async () => {
      latest!.setOpen(false);
    });
    expect(latest!.open).toBe(false);
    expect(rectReads).toBe(1);
  });

  test("pageMenuKey skips layout reads while hidden and PageMenu closes on hide without native call or focus", async () => {
    const target = document.createElement("button");
    document.body.appendChild(target);
    let rectReads = 0;
    target.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 20,
        bottom: 44,
        left: 12,
        right: 80,
        width: 68,
        height: 24,
        x: 12,
        y: 20,
        toJSON: () => ({}),
      } as DOMRect;
    };

    setHidden(document, true);
    let prevented = false;
    const hiddenKey = {
      defaultPrevented: false,
      nativeEvent: { isComposing: false },
      keyCode: 93,
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      shiftKey: false,
      key: "ContextMenu",
      target,
      preventDefault: () => {
        prevented = true;
      },
    } as unknown as ReactKeyboardEvent;
    expect(pageMenuKey(hiddenKey)).toBeNull();
    expect(prevented).toBe(false);
    expect(rectReads).toBe(0);

    // Mounted while hidden: closes immediately and never asks nativeMenu.
    let nativeCalls = 0;
    let closes = 0;
    installNativeMenu(async () => {
      nativeCalls += 1;
      return { picked: "open" };
    });
    const host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
    await act(async () => {
      root!.render(
        <PageMenu
          x={12}
          y={44}
          items={[{ id: "open", label: "Open", run: () => {} }]}
          onClose={() => {
            closes += 1;
          }}
          returnFocus={target}
        />,
      );
      await Promise.resolve();
    });
    expect(nativeCalls).toBe(0);
    expect(closes).toBe(1);

    // Mounted while visible, then hidden: closes via visibilitychange.
    await act(async () => {
      root!.unmount();
    });
    setHidden(document, false);
    installNativeMenu(null);
    closes = 0;
    root = createRoot(host);
    await act(async () => {
      root!.render(
        <PageMenu
          x={12}
          y={44}
          items={[{ id: "open", label: "Open", run: () => {} }]}
          onClose={() => {
            closes += 1;
          }}
          returnFocus={target}
        />,
      );
      await Promise.resolve();
    });
    expect(closes).toBe(0);
    await act(async () => {
      dispatchVisibility(document, true);
    });
    expect(closes).toBe(1);
  });

  test("rowBoxes returns empty without reading getBoundingClientRect while hidden", () => {
    const list = document.createElement("ol");
    const item = document.createElement("li");
    item.dataset.flat = "0";
    item.dataset.path = "0";
    item.dataset.depth = "0";
    let rectReads = 0;
    item.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 100,
        bottom: 124,
        left: 0,
        right: 300,
        width: 300,
        height: 24,
        x: 0,
        y: 100,
        toJSON: () => ({}),
      } as DOMRect;
    };
    list.appendChild(item);
    document.body.appendChild(list);

    setHidden(document, true);
    expect(rowBoxes(list)).toEqual([]);
    expect(rectReads).toBe(0);

    setHidden(document, false);
    const visible = rowBoxes(list);
    expect(visible.length).toBe(1);
    expect(visible[0]!.top).toBe(100);
    expect(rectReads).toBe(1);
  });

  test("ContextMenusCard skips hidden Move to and hidden drag reads, and dismisses picker on hide", async () => {
    const page = await renderPage({ path: "/settings/menus?focus=workspaceRow" });
    await settle();
    try {
      const card = page.container.querySelector<HTMLElement>('[data-card="context-menus"]')!;
      const row = card.querySelector<HTMLElement>('.menu-row[data-key="renameWorkspace"]')!;
      const moveButton = row.querySelector<HTMLButtonElement>('[data-action="move-to"]')!;
      const grip = row.querySelector<HTMLElement>(".menu-row-grip")!;
      const list = card.querySelector<HTMLElement>(".menu-preview")!;

      let moveRectReads = 0;
      moveButton.getBoundingClientRect = () => {
        moveRectReads += 1;
        return {
          top: 50,
          bottom: 70,
          left: 10,
          right: 40,
          width: 30,
          height: 20,
          x: 10,
          y: 50,
          toJSON: () => ({}),
        } as DOMRect;
      };

      let rowRectReads = 0;
      list.querySelectorAll<HTMLElement>(":scope > [data-flat]").forEach((el, idx) => {
        el.getBoundingClientRect = () => {
          rowRectReads += 1;
          return {
            top: 100 + idx * 24,
            bottom: 124 + idx * 24,
            left: 0,
            right: 400,
            width: 400,
            height: 24,
            x: 0,
            y: 100 + idx * 24,
            toJSON: () => ({}),
          } as DOMRect;
        };
      });

      let nativeCalls = 0;
      installNativeMenu(async () => {
        nativeCalls += 1;
        return { picked: null };
      });

      // Hidden Move to… skips both getBoundingClientRect and nativeMenu.
      setHidden(document, true);
      await click(moveButton);
      expect(moveRectReads).toBe(0);
      expect(nativeCalls).toBe(0);
      expect(card.querySelector("[data-picker]")).toBeNull();

      // Hidden grip drag does not start dragging or read row rects.
      await act(async () => {
        grip.dispatchEvent(
          new window.MouseEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            button: 0,
            buttons: 1,
            clientX: 40,
            clientY: 112,
          }),
        );
        grip.dispatchEvent(
          new window.MouseEvent("pointermove", {
            bubbles: true,
            cancelable: true,
            button: 0,
            buttons: 1,
            clientX: 40,
            clientY: 160,
          }),
        );
      });
      expect(rowRectReads).toBe(0);
      expect(list.hasAttribute("data-reordering")).toBe(false);

      // Visible fallback picker opens, then dismisses cleanly when page hides.
      installNativeMenu(null);
      setHidden(document, false);
      await click(moveButton);
      expect(card.querySelector("[data-picker]")).not.toBeNull();

      await act(async () => {
        dispatchVisibility(document, true);
      });
      expect(card.querySelector("[data-picker]")).toBeNull();
    } finally {
      installNativeMenu(null);
      page.unmount();
    }
  });
});
