import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { PaletteMenu } from "./PaletteMenu";
import { paletteSections } from "./paletteMenuModel";
import { translate, type Translate } from "./i18n";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.querySelector("main")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

test("composition Enter does not dispatch or close, then plain Enter does", async () => {
  let picks = 0;
  await act(async () =>
    root!.render(
      <PaletteMenu
        label="Add"
        button={<span>+</span>}
        sections={[
          {
            title: "Tools",
            choices: [{ id: "tool", name: "Tool", description: "Run tool" }],
            onPick: () => {
              picks += 1;
            },
          },
        ]}
      />,
    ),
  );
  const trigger = container.querySelector<HTMLButtonElement>(".acpmux-picker-button")!;
  await act(async () => trigger.click());
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  const composing = new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, isComposing: true });
  Object.defineProperty(composing, "keyCode", { value: 229 });
  await act(async () => input.dispatchEvent(composing));
  expect(picks).toBe(0);
  expect(trigger.getAttribute("aria-expanded")).toBe("true");
  await act(async () => input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true })));
  expect(picks).toBe(1);
  expect(trigger.getAttribute("aria-expanded")).toBe("false");
});

test("Home and End edit the search input; only the listbox navigates first and last", async () => {
  await act(async () =>
    root!.render(
      <PaletteMenu
        label="Add"
        button="+"
        sections={[
          {
            title: "Tools",
            choices: [
              { id: "first", name: "First" },
              { id: "last", name: "Last" },
            ],
          },
        ]}
      />,
    ),
  );
  await act(async () => container.querySelector<HTMLButtonElement>("button")!.click());
  const input = container.querySelector<HTMLInputElement>("input")!;
  const first = input.getAttribute("aria-activedescendant");
  for (const key of ["Home", "End"])
    for (const shiftKey of [false, true]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, shiftKey, bubbles: true, cancelable: true });
      await act(async () => input.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
      expect(input.getAttribute("aria-activedescendant")).toBe(first);
    }
  const list = container.querySelector<HTMLElement>("[role=listbox]")!;
  await act(async () => list.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "End", bubbles: true })));
  expect(input.getAttribute("aria-activedescendant")).not.toBe(first);
  await act(async () => list.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Home", bubbles: true })));
  expect(input.getAttribute("aria-activedescendant")).toBe(first);
});

test("a rejected host action keeps the palette open and reports its source error", async () => {
  const failed = Promise.reject(new Error("Browser unavailable"));
  void failed.catch(() => {});
  const calls: string[] = [];
  const sections = paletteSections(
    (id) => {
      calls.push(id);
      return failed;
    },
    translate,
    [
      {
        id: "browser",
        section: "tools",
        name: "Browser",
        description: "Open a browser",
        icon: "browser",
        keywords: [],
        action: { kind: "command", id: "openBrowser" },
      },
    ],
  );
  await act(async () => root!.render(<PaletteMenu label="Add" button="+" sections={sections} />));
  const trigger = container.querySelector<HTMLButtonElement>("button")!;
  await act(async () => trigger.click());
  await act(async () =>
    container
      .querySelector<HTMLInputElement>("input")!
      .dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true })),
  );
  expect(calls).toEqual(["openBrowser"]);
  expect(trigger.getAttribute("aria-expanded")).toBe("true");
  expect(container.querySelector("[role=alert]")?.textContent).toContain("Browser unavailable");
});

test("palette sections and search use actual Japanese translations", async () => {
  const t: Translate = (key, values) => translate(key, values, "ja");
  const sections = paletteSections(
    () => {},
    t,
    ["tools", "apps", "sessions", "tabs"].map((section) => ({
      id: section,
      section: section as "tools" | "apps" | "sessions" | "tabs",
      name: section,
      description: section,
      icon: "terminal",
      keywords: [],
      action: { kind: "command" as const, id: section },
    })),
  );
  expect(sections.map((section) => section.title)).toEqual(["ツール", "アプリ", "セッション", "開いているタブ"]);
});

test("registry palette sections name the highlighted Return action", () => {
  const sections = paletteSections(
    () => {},
    translate,
    ["tools", "apps", "sessions", "tabs"].map((section) => ({
      id: section,
      section: section as "tools" | "apps" | "sessions" | "tabs",
      name: section,
      description: section,
      icon: "terminal",
      keywords: [],
      action: { kind: "command" as const, id: section },
    })),
  );
  expect(sections.map((section) => section.verb)).toEqual(["Open", "Run", "Open", "Open"]);
});

for (const button of [1, 2]) {
  test(`mouse button ${button} cannot open or dispatch the palette`, async () => {
    let picks = 0;
    await act(async () =>
      root!.render(
        <PaletteMenu
          label="Add"
          button="+"
          sections={[
            {
              title: "Tools",
              choices: [{ id: "tool", name: "Tool" }],
              onPick: () => {
                picks += 1;
              },
            },
          ]}
        />,
      ),
    );
    const trigger = container.querySelector<HTMLButtonElement>("button")!;
    const press = new dom!.window.MouseEvent("pointerdown", { bubbles: true, button });
    Object.defineProperty(press, "pointerType", { value: "mouse" });
    await act(async () => trigger.dispatchEvent(press));
    expect(trigger.getAttribute("aria-expanded")).toBe("false");
    await act(async () => trigger.click());
    await act(async () =>
      container
        .querySelector('[role="option"]')!
        .dispatchEvent(new dom!.window.MouseEvent("mousedown", { bubbles: true, button })),
    );
    expect(picks).toBe(0);
    expect(trigger.getAttribute("aria-expanded")).toBe("true");
    await act(async () =>
      container
        .querySelector('[role="option"]')!
        .dispatchEvent(new dom!.window.MouseEvent("mousedown", { bubbles: true, button: 0 })),
    );
    expect(picks).toBe(1);
    expect(trigger.getAttribute("aria-expanded")).toBe("false");
  });
}

test("Return looks: keycap and verb by default; the footer look adds the outcome under the list", async () => {
  const sections = [
    {
      title: "Chats",
      verb: "Open",
      choices: [
        { id: "a", name: "Fix the login bug", outcome: "opens “Fix the login bug” in this pane" },
        { id: "b", name: "New Browser Tab", description: "Open a browser tab", verb: "Run" },
      ],
    },
  ];
  const keyDown = (key: string) =>
    act(async () =>
      container
        .querySelector<HTMLInputElement>("input")!
        .dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true })),
    );
  await act(async () => root!.render(<PaletteMenu label="Add" button="+" sections={sections} />));
  await act(async () => container.querySelector<HTMLButtonElement>("button")!.click());
  const defaultCaps = container.querySelectorAll(".acpmux-palette-return");
  expect(defaultCaps.length).toBe(1);
  expect(defaultCaps[0]!.textContent).toContain("Open");
  expect(container.querySelector(".acpmux-palette-outcome")).toBeNull();
  expect(container.querySelector<HTMLInputElement>("input")!.placeholder).toBe("Search actions, chats and tabs");
  expect(container.querySelector(".acpmux-menu-description")).toBeNull();

  await act(async () =>
    root!.render(
      <PaletteMenu label="Add" button="+" sections={sections} returnLook="none" quietDescriptions={false} />,
    ),
  );
  expect(container.querySelector(".acpmux-palette-return")).toBeNull();
  expect(container.querySelector(".acpmux-menu-description")?.textContent).toBe("Open a browser tab");

  await act(async () =>
    root!.render(
      <PaletteMenu
        label="Add"
        button="+"
        sections={sections}
        returnLook="footer"
        placeholder="Search"
        quietDescriptions
      />,
    ),
  );
  const caps = container.querySelectorAll(".acpmux-palette-return");
  expect(caps.length).toBe(1);
  expect(caps[0]!.closest("[role=option]")?.getAttribute("aria-selected")).toBe("true");
  expect(caps[0]!.textContent).toContain("Open");
  const input = container.querySelector<HTMLInputElement>("input")!;
  expect(input.placeholder).toBe("Search");
  expect(container.querySelector(".acpmux-palette-outcome")?.textContent).toContain(
    "opens “Fix the login bug” in this pane",
  );
  expect(input.getAttribute("aria-describedby")).toBe(container.querySelector(".acpmux-palette-outcome")!.id);
  expect(container.querySelector(".acpmux-menu-description")).toBeNull();

  await keyDown("ArrowDown");
  expect(container.querySelector(".acpmux-palette-return")?.textContent).toContain("Run");
  expect(container.querySelector(".acpmux-palette-outcome")).toBeNull();
});

test("typing a search query resets highlight to row 0 so Enter executes the top match", async () => {
  const picked: string[] = [];
  await act(async () =>
    root!.render(
      <PaletteMenu
        label="Add"
        button="+"
        sections={[
          {
            title: "Tools",
            choices: [
              { id: "first", name: "First alpha" },
              { id: "second", name: "Second alpha" },
              { id: "third", name: "Third alpha" },
              { id: "fourth", name: "Fourth alpha" },
            ],
            onPick: (id) => {
              picked.push(id);
            },
          },
        ]}
      />,
    ),
  );
  await act(async () => container.querySelector<HTMLButtonElement>("button")!.click());
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  for (let i = 0; i < 3; i += 1) {
    await act(async () =>
      input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true })),
    );
  }
  expect(container.querySelector(".acpmux-menu-active")?.getAttribute("data-value")).toBe("fourth");
  const setValue = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setValue.call(input, "alpha");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  expect(container.querySelector(".acpmux-menu-active")?.getAttribute("data-value")).toBe("first");
  await act(async () => input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true })));
  expect(picked).toEqual(["first"]);
});

test("Escape honors returnFocus=false and clears query without returning focus to trigger", async () => {
  const { jest } = await import("bun:test");
  jest.useFakeTimers();
  try {
    await act(async () =>
      root!.render(
        <PaletteMenu
          label="Add"
          button="+"
          returnFocus={false}
          sections={[{ title: "Tools", choices: [{ id: "tool", name: "Tool" }] }]}
        />,
      ),
    );
    const trigger = container.querySelector<HTMLButtonElement>("button")!;
    await act(async () => trigger.click());
    const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
    const setValue = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    await act(async () => {
      setValue.call(input, "tool");
      input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await act(async () =>
      input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true })),
    );
    await act(async () => {
      jest.runAllTimers();
    });
    expect(trigger.getAttribute("aria-expanded")).toBe("false");
    expect(dom!.window.document.activeElement).not.toBe(trigger);
  } finally {
    jest.useRealTimers();
  }
});

test("window blur invalidates an in-flight pick and clears query", async () => {
  let resolvePick!: () => void;
  await act(async () =>
    root!.render(
      <PaletteMenu
        label="Add"
        button="+"
        sections={[
          {
            title: "Tools",
            choices: [{ id: "tool", name: "Tool" }],
            onPick: () =>
              new Promise<void>((resolve) => {
                resolvePick = resolve;
              }),
          },
        ]}
      />,
    ),
  );
  const trigger = container.querySelector<HTMLButtonElement>("button")!;
  await act(async () => trigger.click());
  const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
  await act(async () => input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true })));
  await act(async () => {
    dom!.window.dispatchEvent(new dom!.window.Event("blur"));
  });
  expect(trigger.getAttribute("aria-expanded")).toBe("false");
  // Reopen before the earlier pick settles: the old pick must not close the freshly opened menu.
  await act(async () => trigger.click());
  expect(trigger.getAttribute("aria-expanded")).toBe("true");
  await act(async () => {
    resolvePick();
    await Promise.resolve();
  });
  expect(trigger.getAttribute("aria-expanded")).toBe("true");
});
