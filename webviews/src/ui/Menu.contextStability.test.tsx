import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { transformSync } from "@babel/core";
import { JSDOM } from "jsdom";
import { act, memo, Profiler, useState, type ReactNode } from "react";
import { createRoot } from "react-dom/client";
import { REACT_COMPILER_TARGET } from "../../reactCompiler.mjs";
import { findBails } from "../../scripts/check-compiler-bails.mjs";
import { settleReact } from "../../test/support/domTeardown";

const MENU_PATH = path.resolve(import.meta.dir, "Menu.tsx");

describe("Menu context split and React Compiler compilation", () => {
  test("Menu.tsx compiles with zero React Compiler bailouts and emits memoization slots", () => {
    const source = readFileSync(MENU_PATH, "utf8");
    expect(findBails(MENU_PATH, source)).toEqual([]);
    const compiled = transformSync(source, {
      filename: MENU_PATH,
      babelrc: false,
      configFile: false,
      parserOpts: { plugins: ["typescript", "jsx"] },
      plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
    });
    expect(compiled?.code ?? "").toContain("react/compiler-runtime");
    expect(compiled?.code ?? "").toMatch(/_c\(\d+\)/);
  });

  const scope = globalThis as Record<string, unknown>;
  const domKeys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLButtonElement",
    "Node",
    "Event",
    "MouseEvent",
    "KeyboardEvent",
    "PointerEvent",
    "MutationObserver",
    "ResizeObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "getComputedStyle",
    "Element",
    "IS_REACT_ACT_ENVIRONMENT",
  ] as const;
  const saved = domKeys.map((key) => [key, Object.getOwnPropertyDescriptor(scope, key)] as const);
  let dom: JSDOM;

  beforeAll(() => {
    dom = new JSDOM("<!doctype html><button id=opener>Opener</button><div id=root></div>", {
      pretendToBeVisual: true,
    });
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      HTMLElement: dom.window.HTMLElement,
      HTMLButtonElement: dom.window.HTMLButtonElement,
      Node: dom.window.Node,
      Event: dom.window.Event,
      MouseEvent: dom.window.MouseEvent,
      KeyboardEvent: dom.window.KeyboardEvent,
      PointerEvent: dom.window.MouseEvent,
      MutationObserver: dom.window.MutationObserver,
      ResizeObserver: class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
      requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
      cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      Element: dom.window.Element,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
  });

  afterAll(async () => {
    await settleReact();
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(scope, key, descriptor);
      else delete scope[key];
    }
  });

  test("unrelated parent re-renders cause zero context-driven MenuButton or MenuPopup re-renders", async () => {
    const { Menu, MenuButton, MenuItem, MenuPopup } = await import("./Menu");
    let buttonRenders = 0;
    let popupRenders = 0;

    const StableMenuBody = memo(function StableMenuBody() {
      return (
        <>
          <Profiler
            id="menu-btn"
            onRender={() => {
              buttonRenders += 1;
            }}
          >
            <MenuButton label="Actions">⋯</MenuButton>
          </Profiler>
          <Profiler
            id="menu-popup"
            onRender={() => {
              popupRenders += 1;
            }}
          >
            <MenuPopup label="Actions">
              <MenuItem onSelect={() => {}}>Copy</MenuItem>
            </MenuPopup>
          </Profiler>
        </>
      );
    });

    let bumpTick: (() => void) | undefined;
    let setControlledOpen: ((open: boolean) => void) | undefined;
    const stableBody: ReactNode = <StableMenuBody />;

    function Parent() {
      const [tick, setTick] = useState(0);
      const [open, setOpen] = useState(false);
      bumpTick = () => setTick((n) => n + 1);
      setControlledOpen = setOpen;
      return (
        <div data-tick={tick}>
          <Menu open={open} onOpenChange={(next) => setOpen(next)}>
            {stableBody}
          </Menu>
        </div>
      );
    }

    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    await act(async () => root.render(<Parent />));
    const mountButtonRenders = buttonRenders;
    const mountPopupRenders = popupRenders;

    for (let i = 0; i < 50; i += 1) {
      await act(async () => {
        bumpTick?.();
      });
    }
    expect(buttonRenders - mountButtonRenders).toBe(0);
    expect(popupRenders - mountPopupRenders).toBe(0);

    // Opening the menu still updates MenuStateContext and renders the button/popup as open.
    await act(async () => {
      setControlledOpen?.(true);
    });
    expect(buttonRenders).toBeGreaterThan(mountButtonRenders);
    const trigger = host.querySelector<HTMLButtonElement>('button[aria-label="Actions"]')!;
    expect(trigger.hasAttribute("data-popup-open")).toBe(true);

    // Closing updates back to closed cleanly.
    await act(async () => {
      setControlledOpen?.(false);
    });
    expect(trigger.hasAttribute("data-popup-open")).toBe(false);
    act(() => root.unmount());
  });
});
