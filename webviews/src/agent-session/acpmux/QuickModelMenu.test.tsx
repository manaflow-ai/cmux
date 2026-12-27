// The compact model menu on the New Tab page (newTabComposer.ts): no 1 to 9 key hints, and More models is a row that shows the tab's other models in place
// (not a submenu), keeps the menu open, and leaves keyboard focus in the menu as the rail changes.
import { afterEach, expect, test } from "bun:test";
import React, { act, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { OnNewTab } from "./newTabComposer";
import type { QuickFamily, QuickModel, QuickProviderLook, QuickSearchField } from "./quickModelMenuModel";
import type { SessionAuth } from "./sessionAuth";
import type { ChatAccountList } from "./chatAccounts";
import { effortLevel, openEffort } from "../../../test/support/effortDropdown";
import { settleReact } from "../../../test/support/domTeardown";

let QuickModelMenu: typeof import("./QuickModelMenu").QuickModelMenu;
const loadQuickModelMenu = async () => {
  QuickModelMenu ??= (await import("./QuickModelMenu")).QuickModelMenu;
  return QuickModelMenu;
};

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  const cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "KeyboardEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame,
    cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  root = undefined;
  await new Promise((resolve) => setTimeout(resolve, 0));
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

const family = (id: string, name: string): QuickFamily => ({
  id,
  name,
  models: ["a", "b", "c"].map((model) => ({
    id: `${id}-${model}`,
    name: `${name} ${model}`,
    family: id,
  })),
  more: ["x", "y"].map((model) => ({
    id: `${id}-${model}`,
    name: `${name} old ${model}`,
    family: id,
  })),
});

type HarnessOptions = {
  onAddHarness?: () => void;
  noMore?: boolean;
  searchField?: QuickSearchField;
  auth?: { verdict: SessionAuth; onLogin(): void };
  cloudConnect?: () => void;
  /// The chat's routes (acpmux's list) and the sign-in acpmux reports for it.
  routes?: ChatAccountList;
  signIn?: string;
};
function Harness({
  newTab,
  onAddHarness,
  noMore,
  searchField,
  auth,
  cloudConnect,
  routes,
  signIn,
}: { newTab: boolean } & HarnessOptions) {
  const [open, setOpen] = useState(false);
  const trigger = useRef<HTMLButtonElement | null>(null);
  const [fast, setFast] = useState(false);
  return (
    <OnNewTab.Provider value={newTab}>
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        menu={{
          auth,
          ...(routes
            ? {
                account: {
                  sessionId: "chat-1",
                  accounts: { list: async () => routes, set: async () => undefined },
                },
              }
            : {}),
          ...(signIn ? { signIn } : {}),
          ...(searchField ? { searchField, search: { find: () => [], pick() {} } } : {}),
          models: [],
          current: "claude-a",
          onModel() {},
          fast: { checked: fast, onChange: setFast },
          families: {
            list: cloudConnect
              ? [
                  {
                    id: "gemini",
                    name: "Gemini",
                    models: [],
                    more: [],
                    note: "Not connected",
                    cloudSoon: true,
                    logInLabel: "Connect Gemini",
                    logIn: cloudConnect,
                  },
                ]
              : [family("claude", "Claude"), family("codex", "Codex")].map((entry) =>
                  noMore ? { ...entry, more: [] } : entry,
                ),
            current: cloudConnect ? "gemini" : "claude",
            onPick() {},
            onAddHarness,
          },
        }}
        onMore={() => {}}
      >
        Model
      </QuickModelMenu>
    </OnNewTab.Provider>
  );
}

async function openMenu(newTab: boolean, options: HarnessOptions = {}) {
  const container = installDom();
  await loadQuickModelMenu();
  await act(async () => {
    root = createRoot(container);
    root.render(<Harness newTab={newTab} {...options} />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
}

const list = () => document.querySelector<HTMLElement>(".acpmux-quick-list")!;
const labels = (scope: ParentNode) => [...scope.querySelectorAll(".acpmux-menu-label")].map((node) => node.textContent);
const disclosure = () => document.querySelector<HTMLElement>(".acpmux-quick-disclosure");

test("a compact Cloud Connect row invokes its Settings action and closes the menu", async () => {
  let connections = 0;
  await openMenu(true, { cloudConnect: () => connections++ });
  const menu = list();
  const connect = [...menu.querySelectorAll<HTMLElement>("[role=menuitem]")].find(
    (item) => item.textContent === "Connect Gemini",
  )!;
  expect(connect.nextElementSibling?.textContent).toBe("Runs on Cloud soon");
  await act(async () => connect.click());
  expect(connections).toBe(1);
  expect(document.querySelector('[data-menu="model"]')?.getAttribute("aria-expanded")).toBe("false");
  expect(document.querySelector('[role="dialog"]')).toBeNull();
});

for (const newTab of [false, true]) {
  for (const state of ["expired", "signedOut"] as const) {
    test(`${newTab ? "New Tab" : "chat"} keeps ${state} recovery available while searching before send`, async () => {
      let logins = 0;
      await openMenu(newTab, {
        searchField: "always",
        auth: {
          verdict: {
            state,
            source: "turn",
            evidenceAt: 1,
            harness: "claude",
            host: null,
            login: { kind: "terminal", command: "claude auth login" },
          },
          onLogin: () => logins++,
        },
      });
      const recovery = () =>
        [...document.querySelectorAll<HTMLElement>('[role="menuitem"]')].find(
          (row) => row.textContent?.trim() === "Sign in to Claude Code",
        );
      expect(recovery()).toBeDefined();
      const input = document.querySelector<HTMLInputElement>(".acpmux-quick-search input")!;
      expect(list().querySelectorAll('[role="menuitemradio"]').length).toBeGreaterThan(0);
      for (const key of "opus")
        await act(async () => {
          list().dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true }));
        });
      await settle();
      expect(input.value).toBe("opus");
      expect(list().querySelectorAll('[role="menuitemradio"]')).toHaveLength(0);
      expect(recovery()).toBeDefined();
      await act(async () => recovery()!.click());
      expect(logins).toBe(1);
    });
  }
}

test("a chat's menu keeps its key hints and More models submenu", async () => {
  await openMenu(false);
  expect(list().querySelectorAll(".ui-menu-shortcut").length).toBeGreaterThan(0);
  expect(disclosure()).toBeNull();
});

test("the model picker omits the redundant session caption and keeps checks in model rows", async () => {
  await openMenu(false);
  expect(list().textContent).not.toContain("Model · this session");
  const rows = [...list().querySelectorAll<HTMLElement>('[role="menuitemradio"]')];
  expect(rows.length).toBeGreaterThan(0);
  expect(rows.every((row) => row.querySelector(".ui-menu-check") || row.querySelector(".ui-menu-shortcut"))).toBe(true);
});

test("on New Tab the menu has no key hints", async () => {
  await openMenu(true);
  expect(list().querySelectorAll(".ui-menu-shortcut").length).toBe(0);
});

test("on New Tab More models shows the tab's other models in place and keeps the menu open", async () => {
  await openMenu(true);
  const row = disclosure()!;
  expect(row.getAttribute("aria-expanded")).toBe("false");
  expect(labels(list())).not.toContain("Claude old x");
  await act(async () => row.click());
  await settle();
  expect(disclosure()?.getAttribute("aria-expanded")).toBe("true");
  const shown = document.querySelector<HTMLElement>(".acpmux-quick-list .acpmux-quick-more-list")!;
  expect(labels(shown)).toEqual(["Claude old x", "Claude old y"]);
  await act(async () => disclosure()!.click());
  await settle();
  expect(disclosure()?.getAttribute("aria-expanded")).toBe("false");
  expect(document.querySelector(".acpmux-quick-list .acpmux-quick-more-list")).toBeNull();
});

test("a rail switch from a shown More models row keeps keyboard focus in the menu", async () => {
  await openMenu(true);
  await act(async () => disclosure()!.click());
  await settle();
  const extra = document.querySelector<HTMLElement>(".acpmux-quick-list .acpmux-quick-more-list [role^='menuitem']")!;
  await act(async () => extra.focus());
  const popup = extra.closest<HTMLElement>(".acpmux-quick-menu")!;
  await act(async () => {
    extra.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }));
  });
  await settle();
  expect(labels(list())).toContain("Codex a");
  expect(popup.contains(document.activeElement)).toBe(true);
});

// The browser layout suite measures actual popup height; JSDOM verifies which rows contribute
// content as the New Tab disclosure opens and closes.
test("on New Tab More models adds only the chosen tab's visible model rows", async () => {
  await openMenu(true);
  const initial = labels(list());
  expect(initial).toContain("Claude a");
  expect(initial).not.toContain("Claude old x");
  await act(async () => disclosure()!.click());
  await settle();
  const expected: string[] = [...initial.slice(0, -1), "Claude old x", "Claude old y", initial.at(-1)!];
  expect(labels(list())).toEqual(expected);
  await act(async () => disclosure()!.click());
  await settle();
  expect(labels(list())).toEqual(initial);
});

test("a chat rail switch replaces the visible model rows", async () => {
  await openMenu(false);
  expect(labels(list())).toContain("Claude a");
  expect(labels(list())).not.toContain("Codex a");
  const codex = document.querySelector<HTMLElement>('.acpmux-quick-rail-tab[aria-label="Codex"]')!;
  await act(async () => codex.click());
  await settle();
  expect(labels(list())).toContain("Codex a");
  expect(labels(list())).not.toContain("Claude a");
});

test("Fast mode exposes one checked menu row with a visual switch and no bare state word", async () => {
  await openMenu(false);
  const fast = document.querySelector<HTMLElement>(".acpmux-quick-fast")!;
  expect(fast.getAttribute("role")).toBe("menuitemcheckbox");
  expect(fast.getAttribute("aria-checked")).toBe("false");
  expect(fast.textContent?.trim()).toBe("Fast mode");
  await act(async () => fast.click());
  await settle();
  expect(document.querySelector(".acpmux-quick-fast")?.getAttribute("aria-checked")).toBe("true");
});

test("New Tab keeps Fast mode in the picker instead of adding a composer bolt", async () => {
  await openMenu(true);
  expect(document.querySelector(".acpmux-fast")).toBeNull();
  const fast = document.querySelector<HTMLElement>(".acpmux-quick-fast")!;
  expect(fast.getAttribute("role")).toBe("menuitemcheckbox");
  expect(fast.getAttribute("aria-checked")).toBe("false");
});

for (const newTab of [false, true]) {
  test(`Add harness is the only extra action with no hidden models (${newTab ? "New Tab" : "chat"})`, async () => {
    let added = 0;
    await openMenu(newTab, { noMore: true, onAddHarness: () => added++ });
    expect(labels(list())).not.toContain("More models");
    expect(labels(list())).not.toContain("Add harness…");
    const add = document.querySelector<HTMLButtonElement>(".acpmux-quick-rail-add")!;
    expect(add).not.toBeNull();
    expect(add.parentElement?.lastElementChild).toBe(add);
    await act(async () => add.click());
    expect(added).toBe(1);
    expect(document.querySelector(".acpmux-quick-menu")).toBeNull();
  });
}

test("expanded New Tab More models contains models only and keeps one Add in the rail", async () => {
  await openMenu(true, { onAddHarness() {} });
  expect(labels(list())).not.toContain("Add harness…");
  await act(async () => disclosure()!.click());
  await settle();
  expect(labels(list())).not.toContain("Add harness…");
  expect(document.querySelectorAll('[aria-label="Add harness…"]').length).toBe(1);
  const expanded = document.querySelector(".acpmux-quick-more-list")!;
  expect(labels(expanded)).toEqual(["Claude old x", "Claude old y"]);
});

for (const searchField of ["always", "typed", "long"] as const) {
  test(`rail arrows reach Add and return to the neighboring harness (${searchField} search)`, async () => {
    await openMenu(false, { onAddHarness() {}, searchField });
    const input = document.querySelector<HTMLInputElement>(".acpmux-quick-search input")!;
    const arrow = async (key: string) => {
      await act(async () =>
        document.activeElement!.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true })),
      );
      await settle();
    };
    const firstRow = document.querySelector<HTMLElement>('.acpmux-quick-list [role="menuitemradio"]')!;
    if (searchField !== "always") expect(input).toBeNull();
    await act(async () => (input ?? firstRow).focus());
    await arrow("ArrowLeft");
    const add = document.querySelector<HTMLButtonElement>(".acpmux-quick-rail-add")!;
    expect(document.activeElement).toBe(add);
    expect(labels(list())).toContain("Claude a");
    expect(add.getAttribute("aria-pressed")).toBeNull();
    for (const key of ["Enter", " "]) {
      const event = new dom!.window.KeyboardEvent("keydown", {
        key,
        bubbles: true,
        cancelable: true,
      });
      await act(async () => add.dispatchEvent(event));
      // Native buttons handle activation; the menu must not consume Space as search text.
      expect(event.defaultPrevented).toBe(false);
      expect(input?.value ?? "").toBe("");
    }
    await arrow("ArrowLeft");
    expect(labels(list())).toContain("Codex a");
    expect(document.activeElement).toBe(input ?? document.querySelector('[aria-label="Codex"].acpmux-quick-rail-tab'));
    await arrow("ArrowRight");
    expect(document.activeElement).toBe(add);
    expect(labels(list())).toContain("Codex a");
    await arrow("ArrowRight");
    expect(labels(list())).toContain("Claude a");
  });
}

test("a compact menu without a rail keeps the route and requires a separate press to use credits", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  const picks: string[] = [];
  function HostedMenu() {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          models: [
            { id: "dual", name: "Particle-1", inferenceMode: "free", prepaidZdr: true },
            { id: "paid", name: "Paid", inferenceMode: "zdr", creditsRequired: true },
          ],
          onModel: () => picks.push("unqualified"),
          onInferencePick: (model, credits) =>
            picks.push(model.id + (credits ? "-credits" : "-" + model.inferenceMode)),
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<HostedMenu />);
  });
  const choose = async (selector: string, index: number) => {
    await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
    await settle();
    await act(async () => document.querySelectorAll<HTMLElement>(selector)[index]!.click());
    await settle();
  };
  const ordinary = '[role="menuitemradio"]:not(.acpmux-quick-credits)';
  await choose(ordinary, 0);
  expect(picks).toEqual(["dual-free"]);
  await choose(ordinary, 1);
  expect(picks).toEqual(["dual-free"]);
  await choose(".acpmux-quick-credits", 0);
  await choose(".acpmux-quick-credits", 1);
  expect(picks).toEqual(["dual-free", "dual-credits", "paid-credits"]);
});

test("inline effort picks a different model and its level together; model names keep effort", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  const picks: { id: string; effort?: string }[] = [];
  const effortPicks: string[] = [];
  function InlineHarness({
    combined = true,
    omitInlineEffort = false,
  }: {
    combined?: boolean;
    omitInlineEffort?: boolean;
  }) {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          ...(omitInlineEffort ? {} : { inlineEffort: combined }),
          models: [],
          current: "a",
          onModel() {},
          effort: {
            levels: [
              { id: "low", name: "Low" },
              { id: "high", name: "High" },
              { id: "ultracode", name: "Ultracode" },
            ],
            current: "high",
            onPick: (value) => effortPicks.push(value),
          },
          families: {
            current: "claude",
            onPick: (row) => void picks.push(row),
            list: [
              {
                id: "claude",
                name: "Claude",
                more: [],
                models: [
                  { id: "a", name: "Model A", family: "claude", efforts: ["low", "high"] },
                  { id: "b", name: "Model B", family: "claude", efforts: ["low"] },
                  { id: "c", name: "Model C", family: "claude", efforts: [] },
                ],
              },
            ],
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<InlineHarness />);
  });
  const open = async () => {
    await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
    await settle();
  };
  await open();
  // The running Model A lists its own two levels and the session-only Ultracode (3); Model B only
  // its one (the menu held 4 levels across both rows before each got its own dropdown).
  expect(await openEffort(document, "Model A")).toHaveLength(3);
  expect(document.querySelector('[aria-label="Model A · Ultracode"]')).toBeTruthy();
  expect((await openEffort(document, "Model B")).map((item) => item.getAttribute("aria-label"))).toEqual([
    "Model B · Low",
  ]);
  expect(document.querySelector('[aria-label="Model B · High"]')).toBeNull();
  await act(async () => (await effortLevel(document, "Model A · Ultracode"))!.click());
  expect(effortPicks).toEqual(["ultracode"]);
  expect(picks).toEqual([]);
  await settle();
  await open();
  await act(async () => (await effortLevel(document, "Model B · Low"))!.click());
  expect(picks.map(({ id, effort }) => ({ id, effort }))).toEqual([{ id: "b", effort: "low" }]);
  await settle();
  await open();
  await act(async () => {
    const name = [...document.querySelectorAll<HTMLElement>(".acpmux-quick-item")].find((row) =>
      row.textContent?.includes("Model B"),
    );
    name!.click();
  });
  expect(picks.at(-1)?.id).toBe("b");
  expect(picks.at(-1)?.effort).toBe("low");
  await settle();
  await open();
  await act(async () => (await effortLevel(document, "Model A · Low"))!.click());
  expect(effortPicks).toEqual(["ultracode", "low"]);
  expect(picks.at(-1)?.id).toBe("b");
  expect(picks).toHaveLength(2);
  expect(picks.at(-1)?.effort).toBe("low");
  await settle();
  await act(async () => root!.render(<InlineHarness combined={false} />));
  await open();
  expect(document.querySelectorAll(".acpmux-quick-effort-trigger, .acpmux-quick-effort-segment")).toHaveLength(0);
  expect(labels(list())).toContain("Effort");
  await act(async () => root!.render(<InlineHarness omitInlineEffort />));
  await settle();
  expect(document.querySelectorAll(".acpmux-quick-effort-trigger, .acpmux-quick-effort-segment")).toHaveLength(0);
  expect(labels(list())).toContain("Effort");
});

test.each([
  ["Low", "low"],
  ["Ultracode", "ultracode"],
])("current-model inline %s pick keeps a searched Fast request on its plain tier", async (name, level) => {
  const container = installDom();
  await loadQuickModelMenu();
  const effortPicks: string[] = [];
  const fastPicks: boolean[] = [];
  const combos: QuickModel[] = [];
  function InlineFastHarness() {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          inlineEffort: true,
          models: [],
          current: "a",
          onModel() {},
          effort: {
            levels: [
              { id: "low", name: "Low" },
              { id: "high", name: "High" },
              { id: "ultracode", name: "Ultracode" },
            ],
            current: "high",
            onPick: (value) => effortPicks.push(value),
          },
          fast: { checked: false, onChange: (value) => fastPicks.push(value) },
          families: {
            current: "claude",
            onPick: (model) => void combos.push(model),
            list: [
              {
                id: "claude",
                name: "Claude",
                more: [],
                models: [{ id: "a", name: "Model A", family: "claude", efforts: ["low", "high"], fast: true }],
              },
            ],
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<InlineFastHarness />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  await act(async () => (await effortLevel(document, `Model A · ${name}`))!.click());
  // The level goes through the reported option (Ultracode is no catalog effort a combo could land);
  // Fast goes through the combo, which maps it onto the option's plain tier, never the toggle, which
  // would restore a remembered ultrafast.
  expect(effortPicks).toEqual([level]);
  expect(combos.map(({ id, effort, fast }) => ({ id, effort, fast }))).toEqual([
    { id: "a", effort: undefined, fast: true },
  ]);
  expect(fastPicks).toEqual([]);
});

test("provider submenu and expanded rows keep the current model's Effort fallback", async () => {
  const model = {
    id: "a",
    name: "Model A",
    family: "claude",
    efforts: ["low", "high"],
    offers: [
      { id: "a-anthropic", name: "Model A", family: "claude", efforts: ["low", "high"], provider: "Anthropic" },
      { id: "a-openai", name: "Model A", family: "claude", efforts: ["low", "high"], provider: "OpenAI" },
    ],
  };
  for (const providerLook of ["submenu", "expanded"] as const) {
    const container = installDom();
    await loadQuickModelMenu();
    function ProviderHarness() {
      const trigger = useRef<HTMLButtonElement | null>(null);
      const [open, setOpen] = useState(false);
      return (
        <QuickModelMenu
          open={open}
          onOpenChange={setOpen}
          trigger={trigger}
          chip={{ "data-menu": "model", label: "Model", title: "Model" }}
          onMore={() => {}}
          menu={{
            inlineEffort: true,
            providers: providerLook,
            models: [],
            current: "a",
            onModel() {},
            effort: {
              levels: [
                { id: "low", name: "Low" },
                { id: "high", name: "High" },
              ],
              current: "high",
              onPick() {},
            },
            families: {
              current: "claude",
              onPick() {},
              list: [{ id: "claude", name: "Claude", more: [], models: [model] }],
            },
          }}
        >
          Model
        </QuickModelMenu>
      );
    }
    await act(async () => {
      root = createRoot(container);
      root.render(<ProviderHarness />);
    });
    await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
    await settle();
    expect(document.querySelectorAll(".acpmux-quick-effort-segment")).toHaveLength(0);
    expect(labels(list())).toContain("Effort");
    await act(async () => {
      root!.unmount();
      root = undefined;
    });
  }
});

test("the running model keeps session-only effort levels and calls effort.onPick", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  const picked: string[] = [];
  function CurrentModel() {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          inlineEffort: true,
          models: [{ id: "a", name: "Model A", efforts: ["low", "high"] }],
          current: "a",
          onModel() {},
          // A menu without families opts into inline rows only with the combined callback.
          onModelEffort() {},
          effort: {
            levels: [
              { id: "low", name: "Low" },
              { id: "high", name: "High" },
              { id: "ultracode", name: "Ultracode" },
            ],
            current: "high",
            onPick: (value) => picked.push(value),
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<CurrentModel />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  expect(await openEffort(document, "Model A")).toHaveLength(3);
  await act(async () => (await effortLevel(document, "Model A · Ultracode"))!.click());
  expect(picked).toEqual(["ultracode"]);
});

test("the fallback Effort submenu remains when the running model is folded away", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  function FoldedModel() {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          inlineEffort: true,
          models: [{ id: "top", name: "Top model", efforts: ["low", "high"] }],
          current: "folded",
          onModel() {},
          effort: {
            levels: [
              { id: "low", name: "Low" },
              { id: "high", name: "High" },
            ],
            current: "high",
            onPick() {},
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<FoldedModel />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  expect(
    [...document.querySelectorAll<HTMLElement>(".acpmux-quick-sub")].some((row) =>
      row.textContent?.startsWith("Effort"),
    ),
  ).toBe(true);
});

for (const location of ["top", "more", "provider"] as const) {
  for (const capability of ["absent", "empty"] as const) {
    test(`the current ${location} model respects ${capability} effort capability in every control`, async () => {
      const container = installDom();
      await loadQuickModelMenu();
      const current: QuickModel = {
        id: "current",
        name: "Current model",
        family: "claude",
        ...(capability === "empty" ? { efforts: [] } : {}),
      };
      const top: QuickModel = { id: "top", name: "Top model", family: "claude" };
      function CapabilityMenu() {
        const trigger = useRef<HTMLButtonElement | null>(null);
        const [open, setOpen] = useState(false);
        return (
          <QuickModelMenu
            open={open}
            onOpenChange={setOpen}
            trigger={trigger}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            onMore={() => {}}
            menu={{
              inlineEffort: true,
              models: [],
              current: "current",
              onModel() {},
              effort: {
                levels: [
                  { id: "low", name: "Low" },
                  { id: "high", name: "High" },
                  { id: "ultracode", name: "Ultracode" },
                ],
                current: "high",
                onPick() {},
              },
              families: {
                current: "claude",
                onPick() {},
                list: [
                  {
                    id: "claude",
                    name: "Claude",
                    models:
                      location === "top"
                        ? [current]
                        : location === "provider"
                          ? [{ ...top, offers: [{ ...current, provider: "Route" }] }]
                          : [top],
                    more: location === "more" ? [current] : [],
                  },
                ],
              },
            }}
          >
            Model
          </QuickModelMenu>
        );
      }
      await act(async () => {
        root = createRoot(container);
        root.render(<CapabilityMenu />);
      });
      await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
      await settle();
      const segments = await openEffort(document);
      const fallback = [...document.querySelectorAll(".acpmux-quick-sub")].find((row) =>
        row.textContent?.startsWith("Effort"),
      );
      if (capability === "empty") {
        expect(segments).toHaveLength(0);
        expect(fallback).toBeUndefined();
      } else {
        expect(segments.length > 0 || Boolean(fallback)).toBe(true);
      }
      expect(document.querySelectorAll('[role^="menuitem"] [role^="menuitem"]')).toHaveLength(0);
    });
  }
}

test.each(["submenu", "expanded"] as QuickProviderLook[])(
  "provider %s controls never nest menu items",
  async (providers) => {
    const container = installDom();
    await loadQuickModelMenu();
    function ProviderMenu() {
      const trigger = useRef<HTMLButtonElement | null>(null);
      const [open, setOpen] = useState(false);
      return (
        <QuickModelMenu
          open={open}
          onOpenChange={setOpen}
          trigger={trigger}
          chip={{ "data-menu": "model", label: "Model", title: "Model" }}
          onMore={() => {}}
          menu={{
            inlineEffort: true,
            models: [
              {
                id: "a",
                name: "Shared model",
                efforts: ["low", "high"],
                offers: [
                  { id: "a", name: "Shared model", family: "", provider: "Route A" },
                  { id: "b", name: "Shared model", family: "", provider: "Route B" },
                ],
              },
            ],
            providers,
            current: "a",
            onModel() {},
            effort: {
              levels: [
                { id: "low", name: "Low" },
                { id: "high", name: "High" },
              ],
              current: "high",
              onPick() {},
            },
          }}
        >
          Model
        </QuickModelMenu>
      );
    }
    await act(async () => {
      root = createRoot(container);
      root.render(<ProviderMenu />);
    });
    await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
    await settle();
    if (providers === "submenu") {
      const row = [...document.querySelectorAll<HTMLElement>(".acpmux-quick-sub")].find((node) =>
        node.textContent?.includes("Shared model"),
      )!;
      await act(async () => row.click());
      await settle();
    }
    expect(
      [...document.querySelectorAll('[role="menuitemradio"]')].some((row) => row.textContent?.includes("Route B")),
    ).toBe(true);
    expect(document.querySelectorAll('[role^="menuitem"] [role^="menuitem"]')).toHaveLength(0);
  },
);

test("an empty harness list does not claim an empty search had no matches", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <QuickModelMenu
        open
        onOpenChange={() => undefined}
        trigger={{ current: null }}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => undefined}
        menu={{
          models: [],
          current: undefined,
          onModel: () => undefined,
          families: {
            list: [{ id: "claude", name: "Claude Code", models: [], more: [] }],
            current: "claude",
            onPick: () => undefined,
          },
        }}
      >
        Model
      </QuickModelMenu>,
    );
  });
  await settle();
  const text = document.querySelector(".acpmux-quick-note")?.textContent?.trim();
  expect(text).toBe("No models yet. Refresh to ask the agent again.");
  expect(text).not.toBe("No matching models");
});

// https://github.com/manaflow-ai/cmux/issues/29915: effort showed only as "Medium >" on the running
// row; the chat's own tab drew a blank column on its other models until pointed at.
test("every model row with levels names one at rest, on the chat's own tab too", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  function OwnTabHarness() {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          inlineEffort: true,
          models: [],
          current: "opus",
          onModel() {},
          effort: {
            current: "high",
            levels: [
              { id: "low", name: "Low" },
              { id: "high", name: "High" },
            ],
            onPick() {},
          },
          families: {
            current: "claude",
            onPick() {},
            list: [
              {
                id: "claude",
                name: "Claude",
                more: [],
                models: [
                  { id: "opus", name: "Opus", family: "claude", efforts: ["low", "high"] },
                  {
                    id: "sonnet",
                    name: "Sonnet",
                    family: "claude",
                    efforts: ["low", "medium"],
                    defaultEffort: "medium",
                  },
                ],
              },
            ],
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<OwnTabHarness />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  const rowOf = (name: string) =>
    [...document.querySelectorAll<HTMLElement>(".acpmux-quick-model-effort")].find((node) =>
      node.querySelector(".acpmux-menu-label")?.textContent?.includes(name),
    )!;
  const opus = rowOf("Opus");
  expect(opus.hasAttribute("data-running")).toBe(true);
  expect(opus.querySelector(".acpmux-quick-effort-now")?.textContent).toContain("High");
  const sonnet = rowOf("Sonnet");
  expect(sonnet.hasAttribute("data-held")).toBe(true);
  expect(sonnet.querySelector(".acpmux-quick-effort-now")?.textContent).toContain("Medium");
});

// Leo 2026-10-31: "Why is there no fast mode for codex". Another tab's
// models get the same Fast mode row and effort column as the chat's own: the row holds the choice
// (off as the menu opens) and a model picked there lands with it.
test("another tab whose models honor Fast mode draws the Fast row and lands its pick with it", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  const picks: QuickModel[] = [];
  function OtherTabHarness() {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          inlineEffort: true,
          models: [],
          current: "opus",
          onModel() {},
          fast: { checked: false, onChange() {} },
          families: {
            current: "claude",
            onPick: (model) => void picks.push(model),
            list: [
              {
                id: "claude",
                name: "Claude",
                more: [],
                models: [{ id: "opus", name: "Opus", family: "claude", efforts: ["low", "medium"], canFast: true }],
              },
              {
                id: "codex",
                name: "Codex",
                more: [],
                models: [
                  {
                    id: "sol",
                    name: "Sol",
                    family: "codex",
                    efforts: ["low", "medium", "high"],
                    defaultEffort: "medium",
                    canFast: true,
                  },
                ],
              },
            ],
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<OtherTabHarness />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  await act(async () => document.querySelector<HTMLElement>('.acpmux-quick-rail-tab[aria-label="Codex"]')!.click());
  await settle();
  // The effort column names the level a pick lands, at rest.
  const row = [...document.querySelectorAll<HTMLElement>(".acpmux-quick-model-effort")].find((node) =>
    node.textContent?.includes("Sol"),
  )!;
  expect(row.hasAttribute("data-held")).toBe(true);
  expect(row.querySelector(".acpmux-quick-effort-now")?.textContent).toContain("Medium");
  const fast = document.querySelector<HTMLElement>(".acpmux-quick-fast")!;
  expect(fast.getAttribute("aria-checked")).toBe("false");
  await act(async () => fast.click());
  await settle();
  expect(document.querySelector(".acpmux-quick-fast")?.getAttribute("aria-checked")).toBe("true");
  const sol = [...document.querySelectorAll<HTMLElement>('.acpmux-quick-item[role="menuitemradio"]')].find((node) =>
    node.textContent?.includes("Sol"),
  )!;
  await act(async () => sol.click());
  await settle();
  expect(picks.map(({ id, fast }) => ({ id, fast }))).toEqual([{ id: "sol", fast: true }]);
});

// Leo 2026-10-31: "Hell why do you guys stillllllllllllllllllllll show these as separate
// HARNESSES" / "The app server the sr" / "Where is the accounts". The
// symbols row has one tab per model family; a family's routes (direct CLI, the SR route, the app
// server, a work login) are an Account choice in the menu, never tabs.
const route = (id: string, name: string, group: string, extra: Partial<QuickFamily> = {}): QuickFamily => ({
  id,
  name,
  group,
  models: [{ id: `${id}-m`, name: `${name} model`, family: id }],
  more: [],
  ...extra,
});
const familyRail = [
  route("claude", "Claude Code", "claude"),
  route("claude-sr2", "Claude Code (sr2)", "claude"),
  route("claude-work", "Claude Code (work)", "claude", { launch: true, models: [] }),
  route("codex", "Codex", "openai"),
  route("codex-app-server", "Codex (app-server)", "openai"),
  route("vercel", "Vercel AI Gateway", "vercel"),
];

test("familyTabs: one tab per model family, its routes in rail order", async () => {
  const { familyTabs } = await import("./quickModelMenuModel");
  const tabs = familyTabs(familyRail);
  expect(tabs.map((tab) => [tab.key, tab.name, tab.routes.map((entry) => entry.id)])).toEqual([
    ["claude", "Claude Code", ["claude", "claude-sr2", "claude-work"]],
    ["openai", "Codex", ["codex", "codex-app-server"]],
    ["vercel", "Vercel AI Gateway", ["vercel"]],
  ]);
});

test("familyTabs: the cmux tab sits under Antigravity and over OpenCode, else over OpenCode, Codex, or Claude", async () => {
  const { familyTabs } = await import("./quickModelMenuModel");
  // Its tab is the cmux mark's brand: the entry has no family of its own.
  const cmux = route("cmux-models", "cmux", "", { mark: "provider:cmux" });
  const keys = (list: QuickFamily[]) => familyTabs(list).map((tab) => tab.key);
  const gemini = route("gemini", "Gemini CLI", "gemini");
  const opencode = route("opencode", "OpenCode", "opencode");
  const vercel = route("vercel", "Vercel AI Gateway", "vercel");
  const claude = route("claude", "Claude Code", "claude");
  const codex = route("codex", "Codex", "openai");
  // Antigravity present: cmux goes directly under it, over OpenCode, whether it started at the end (this Mac) or
  // first (Cloud).
  expect(keys([claude, codex, opencode, vercel, gemini, cmux])).toEqual([
    "claude",
    "openai",
    "gemini",
    "cmux",
    "opencode",
    "vercel",
  ]);
  expect(keys([cmux, claude, codex, gemini, opencode])).toEqual(["claude", "openai", "gemini", "cmux", "opencode"]);
  // No Antigravity: directly over OpenCode.
  expect(keys([cmux, claude, codex, opencode, vercel])).toEqual(["claude", "openai", "cmux", "opencode", "vercel"]);
  // Neither: under Codex, else under Claude, else where it was.
  expect(keys([claude, codex, vercel, cmux])).toEqual(["claude", "openai", "cmux", "vercel"]);
  expect(keys([cmux, claude, codex])).toEqual(["claude", "openai", "cmux"]);
  expect(keys([claude, vercel, cmux])).toEqual(["claude", "cmux", "vercel"]);
  expect(keys([vercel, cmux])).toEqual(["vercel", "cmux"]);
});

test("familyTabs: Antigravity is a route of the Antigravity tab, drawn with the Antigravity mark", async () => {
  const { familyTabs, leadRoute } = await import("./quickModelMenuModel");
  const gemini: QuickFamily = {
    id: "gemini",
    name: "Antigravity",
    mark: "gemini",
    models: [{ id: "gemini-3.8-flash", name: "3.8 Flash", family: "gemini" }],
    more: [],
    unavailable: true,
  };
  const antigravity: QuickFamily = {
    id: "antigravity",
    name: "Antigravity",
    mark: "antigravity",
    models: [{ id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", family: "antigravity" }],
    more: [],
  };
  const tabs = familyTabs([gemini, antigravity]);
  expect(tabs.map((tab) => [tab.key, tab.name, tab.mark, tab.routes.map((route) => route.id)])).toEqual([
    ["gemini", "Antigravity", "antigravity", ["gemini", "antigravity"]],
  ]);
  // The tab opens on the route that can start: Gemini CLI failed its probe (not signed in), even
  // when it is the new chat's harness.
  expect(leadRoute(tabs[0]!, "gemini").id).toBe("antigravity");
  expect(leadRoute(tabs[0]!, undefined).id).toBe("antigravity");
  // A Gemini CLI that can start keeps its place as the chat's own route, while new tabs and forks
  // from other harnesses prefer Antigravity over legacy Gemini CLI even before Gemini CLI's probe fails.
  const ready = familyTabs([{ ...gemini, unavailable: undefined }, antigravity]);
  expect(leadRoute(ready[0]!, "gemini").id).toBe("gemini");
  expect(leadRoute(ready[0]!, undefined).id).toBe("antigravity");
  expect(leadRoute(ready[0]!, "claude").id).toBe("antigravity");
  // Search deduplication also routes Gemini 4 Neon to Antigravity instead of legacy Gemini CLI.
  const { searchGroups } = await import("./quickModelMenuModel");
  const neonGemini: QuickFamily = {
    ...gemini,
    unavailable: undefined,
    models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon", family: "gemini" }],
  };
  const neonAntigravity: QuickFamily = {
    ...antigravity,
    models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon", family: "antigravity" }],
  };
  const found = searchGroups(
    [neonGemini.models[0]!, neonAntigravity.models[0]!],
    [neonGemini, neonAntigravity],
    "claude",
  );
  expect(found).toHaveLength(1);
  expect(found[0]!.rows.map((row) => [row.id, row.family])).toEqual([["gemini-4-neon", "antigravity"]]);
  // One product's routes keep their own name and mark.
  expect(familyTabs(familyRail)[0]?.mark).toBeUndefined();
});

// Leo 2026-11-30 (ask-a0ed00f7cf): "it says gemini cli instead of antigravity cli". Neither installed:
// the tab reads "Antigravity not installed", so its Install… is Antigravity's, not Gemini CLI's.
test("leadRoute: a tab with nothing installed opens on the route it is named for", async () => {
  const { familyTabs, leadRoute } = await import("./quickModelMenuModel");
  const missing = (id: string, name: string, mark: string): QuickFamily => ({
    id,
    name,
    mark,
    models: [],
    more: [],
    note: "Not installed",
    notInstalled: true,
    setUp: () => undefined,
  });
  const tabs = familyTabs([
    missing("gemini", "Gemini CLI", "gemini"),
    missing("antigravity", "Antigravity", "antigravity"),
  ]);
  expect(tabs.map((tab) => [tab.name, tab.routes.map((route) => route.id)])).toEqual([
    ["Antigravity", ["gemini", "antigravity"]],
  ]);
  expect(leadRoute(tabs[0]!, undefined).id).toBe("antigravity");
  // Also when the new chat's harness is the missing Gemini CLI.
  expect(leadRoute(tabs[0]!, "gemini").id).toBe("antigravity");
  // An installed but signed-out Gemini CLI that runs the chat keeps its tab (its Log In).
  const signedOut = familyTabs([
    { ...missing("gemini", "Gemini CLI", "gemini"), notInstalled: undefined, setUp: undefined, note: "Signed out" },
    missing("antigravity", "Antigravity", "antigravity"),
  ]);
  expect(leadRoute(signedOut[0]!, "gemini").id).toBe("gemini");
  // Installed Antigravity with models still leads as before.
  const installed = familyTabs([
    missing("gemini", "Gemini CLI", "gemini"),
    {
      id: "antigravity",
      name: "Antigravity",
      mark: "antigravity",
      models: [{ id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", family: "antigravity" }],
      more: [],
    },
  ]);
  expect(leadRoute(installed[0]!, "gemini").id).toBe("antigravity");
});

test("leadRoute: Antigravity tab never falls back to legacy gemini when both share the Antigravity display name", async () => {
  const { familyTabs, leadRoute } = await import("./quickModelMenuModel");
  const signedOutRoute = (id: string, mark: string, note = "Signed out"): QuickFamily => ({
    id,
    name: "Antigravity",
    mark,
    models: [],
    more: [],
    note,
    logIn: () => undefined,
  });
  const missingRoute = (id: string, mark: string): QuickFamily => ({
    id,
    name: "Antigravity",
    mark,
    models: [],
    more: [],
    note: "Not installed",
    notInstalled: true,
    setUp: () => undefined,
  });

  // Both installed and signed out (the real state when agy is signed out and gemini is also on PATH).
  const bothSignedOut = familyTabs([signedOutRoute("gemini", "gemini"), signedOutRoute("antigravity", "antigravity")]);
  expect(leadRoute(bothSignedOut[0]!, undefined).id).toBe("antigravity");
  expect(leadRoute(bothSignedOut[0]!, "claude").id).toBe("antigravity");
  expect(leadRoute(bothSignedOut[0]!, "gemini").id).toBe("antigravity");

  // Antigravity checking while gemini is signed out.
  const checking = familyTabs([
    signedOutRoute("gemini", "gemini"),
    signedOutRoute("antigravity", "antigravity", "Checking…"),
  ]);
  expect(leadRoute(checking[0]!, "claude").id).toBe("antigravity");

  // Neither installed, both displaying "Antigravity".
  const bothMissing = familyTabs([missingRoute("gemini", "gemini"), missingRoute("antigravity", "antigravity")]);
  expect(leadRoute(bothMissing[0]!, undefined).id).toBe("antigravity");

  // Signed-out gemini running while Antigravity is ready: Antigravity wins.
  const agyReady = familyTabs([
    signedOutRoute("gemini", "gemini"),
    {
      id: "antigravity",
      name: "Antigravity",
      mark: "antigravity",
      models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon", family: "antigravity" }],
      more: [],
    },
  ]);
  expect(leadRoute(agyReady[0]!, "gemini").id).toBe("antigravity");
});

// cmux#57125: "lets move gemini above github copilot and on top of opencode as well.. under codex".
test("familyTabs: the Gemini tab sits directly under Codex, above GitHub Copilot and OpenCode", async () => {
  const { familyTabs } = await import("./quickModelMenuModel");
  const rail = [
    route("claude", "Claude Code", "claude"),
    route("codex", "Codex", "openai"),
    route("github-copilot", "GitHub Copilot", "copilot"),
    route("opencode", "OpenCode", "opencode"),
    route("pi", "Pi", "pi"),
    route("gemini", "Antigravity", "", { group: undefined, mark: "gemini" }),
    route("antigravity", "Antigravity", "", { group: undefined, mark: "antigravity" }),
  ];
  expect(familyTabs(rail).map((tab) => [tab.key, tab.mark ?? null])).toEqual([
    ["claude", null],
    ["openai", null],
    ["gemini", "antigravity"],
    ["copilot", null],
    ["opencode", null],
    ["pi", null],
  ]);
  // Without a Codex tab the rail keeps its own order.
  expect(familyTabs(rail.filter((entry) => entry.id !== "codex")).map((tab) => tab.key)).toEqual([
    "claude",
    "copilot",
    "opencode",
    "pi",
    "gemini",
  ]);
});

test("searchGroups: a family's routes share one heading and list a model once", async () => {
  const { searchGroups } = await import("./quickModelMenuModel");
  const found: QuickModel[] = [
    { id: "opus", name: "Opus", family: "claude-sr2" },
    { id: "opus", name: "Opus", family: "claude" },
    { id: "sol", name: "Sol", family: "codex-app-server" },
  ];
  const groups = searchGroups(found, familyRail, "claude");
  expect(groups.map((group) => [group.name, group.rows.map((row) => `${row.family}/${row.id}`)])).toEqual([
    ["Claude Code", ["claude/opus"]],
    ["Codex", ["codex-app-server/sol"]],
  ]);
});

test("the symbols row draws one tab per family and the Account row switches its route", async () => {
  const container = installDom();
  await loadQuickModelMenu();
  const launched: string[] = [];
  function FamilyHarness() {
    const trigger = useRef<HTMLButtonElement | null>(null);
    const [open, setOpen] = useState(false);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          models: [],
          current: "claude-sr2-m",
          onModel() {},
          harnessPlacement: "symbols",
          families: { current: "claude-sr2", onPick() {}, onLaunch: (id) => void launched.push(id), list: familyRail },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  await act(async () => {
    root = createRoot(container);
    root.render(<FamilyHarness />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  const tabNames = () =>
    [...document.querySelectorAll<HTMLElement>(".acpmux-quick-rail-tab:not(.acpmux-quick-rail-add)")].map((tab) =>
      tab.getAttribute("aria-label"),
    );
  expect(tabNames()).toEqual(["Claude Code", "Codex", "Vercel AI Gateway"]);
  // The Claude tab opens on the chat's own route, and the Account row names it.
  expect(document.querySelector('.acpmux-quick-rail-tab[aria-pressed="true"]')?.getAttribute("aria-label")).toBe(
    "Claude Code",
  );
  expect(labels(list())).toContain("Claude Code (sr2) model");
  const account = () => document.querySelector<HTMLElement>(".acpmux-quick-account")!;
  expect(account().textContent).toContain("Claude Code (sr2)");
  await act(async () => account().click());
  await settle();
  const routes = () => [...document.querySelectorAll<HTMLElement>(".acpmux-quick-route")];
  expect(routes().map((item) => item.querySelector(".acpmux-menu-label")?.textContent)).toEqual([
    "Claude Code",
    "Claude Code (sr2)",
    "Claude Code (work)",
  ]);
  expect(routes()[1]!.getAttribute("aria-checked")).toBe("true");
  await act(async () => routes()[0]!.click());
  await settle();
  expect(labels(list())).toContain("Claude Code model");
  expect(labels(list())).not.toContain("Claude Code (sr2) model");
  // A route with no models of its own starts its harness, as its tab did.
  if (!document.querySelector(".acpmux-quick-route")) {
    await act(async () => account().click());
    await settle();
  }
  await act(async () => routes()[2]!.click());
  await settle();
  expect(launched).toEqual(["claude-work"]);
  // Codex is one tab: its default route is its first, and internal transport routes (app-server)
  // stay hidden from the Account switcher when no SR2 routes or chat accounts are present.
  if (!document.querySelector(".acpmux-quick-account")) {
    await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
    await settle();
  }
  await act(async () => document.querySelector<HTMLElement>('.acpmux-quick-rail-tab[aria-label="Codex"]')!.click());
  await settle();
  expect(labels(list())).toContain("Codex model");
  expect(document.querySelector(".acpmux-quick-account")).toBeNull();
});

test("ordinary placement changes the open picker and resetting it restores the legacy choice", async () => {
  const { setComposerSettings } = await import("./composerSettings");
  const { setChatDisplay } = await import("./chatDisplay");
  const { HARNESS_PLACEMENT_KEY } = await import("../../ui/harnessPlacement");
  setComposerSettings({ harnessPlacement: "left" });
  setChatDisplay({});
  try {
    await openMenu(false);
    const placement = () =>
      [...(document.querySelector(".acpmux-quick-railed")?.classList ?? [])]
        .find((name) => name.startsWith("acpmux-quick-placement-"))
        ?.replace("acpmux-quick-placement-", "");
    expect(placement()).toBe("left");
    for (const value of ["symbols", "top", "compact"]) {
      await act(async () => setChatDisplay({ [HARNESS_PLACEMENT_KEY]: value }));
      expect(placement()).toBe(value);
    }
    await act(async () => setChatDisplay({}));
    expect(placement()).toBe("left");
    await act(async () =>
      setChatDisplay({ [HARNESS_PLACEMENT_KEY]: "left", [`${HARNESS_PLACEMENT_KEY}.managed`]: "top" }),
    );
    expect(placement()).toBe("top");
  } finally {
    await act(async () => {
      setChatDisplay({});
      setComposerSettings({ harnessPlacement: "symbols" });
    });
  }
});

// cmux#63167: with no route bound, the Account row named "CLI login" whatever the harness signs in
// with (a chat on SR2). It names the sign-in acpmux reports; a bound route still names its account.
for (const [why, routes, signIn, shown] of [
  ["a reported sign-in", { accounts: [] }, "Claude subscription (keychain)", "Claude subscription"],
  // cmux#66547: a launcher's pool is not an account of its own; the row names the default as a
  // new chat on the harness does.
  ["a launcher's sign-in", { accounts: [] }, "SR2 token (sr2 claude)", "CLI login"],
  ["a launcher's renamed sign-in", { accounts: [] }, "SR2 account pool (sr2 claude)", "CLI login"],
  ["no reported sign-in", { accounts: [] }, undefined, "CLI login"],
  [
    "a bound route",
    { accounts: [{ id: "max", name: "Max", kind: "direct-subscription" }], active: "max", scope: "chat" },
    "API key (ANTHROPIC_API_KEY, from route Max)",
    "Max",
  ],
] satisfies [string, ChatAccountList, string | undefined, string][]) {
  test(`the Account row with ${why} names ${shown} (#63167)`, async () => {
    await openMenu(false, { routes, ...(signIn ? { signIn } : {}) });
    await settle();
    const account = document.querySelector<HTMLElement>(".acpmux-quick-account")!;
    expect(account.textContent).toContain(shown);
    if (shown !== "CLI login") expect(account.textContent).not.toContain("CLI login");
  });
}

test("picking a new model in the compact menu clamps thinking to the new model's nearest supported level", async () => {
  await loadQuickModelMenu();
  const container = installDom();
  const picked: QuickModel[] = [];
  function App() {
    const [open, setOpen] = useState(false);
    const trigger = useRef<HTMLButtonElement | null>(null);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          models: [],
          current: "gemini-4-neon",
          onModel: () => {},
          effort: {
            levels: [
              { id: "low", name: "Low" },
              { id: "medium", name: "Medium" },
              { id: "high", name: "High" },
              { id: "xhigh", name: "Extra" },
            ],
            current: "xhigh",
            onPick: () => {},
          },
          families: {
            list: [
              {
                id: "antigravity",
                name: "Antigravity",
                models: [
                  {
                    id: "gemini-4-neon",
                    name: "Gemini 4 Neon",
                    family: "antigravity",
                    efforts: ["low", "medium", "high", "xhigh"],
                    defaultEffort: "medium",
                  },
                  {
                    id: "gemini-4-carbon",
                    name: "Gemini 4 Carbon",
                    family: "antigravity",
                    efforts: ["low", "medium", "high"],
                    defaultEffort: "medium",
                  },
                ],
                more: [],
              },
            ],
            current: "antigravity",
            onPick: (row) => {
              picked.push(row);
            },
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  root = createRoot(container);
  await act(async () => {
    root!.render(<App />);
  });
  await act(async () => {
    container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click();
  });
  await settle();
  const rows = Array.from(document.querySelectorAll<HTMLElement>(".acpmux-quick-item"));
  const carbon = rows.find((el) => el.textContent?.includes("Gemini 4 Carbon"));
  expect(carbon).toBeTruthy();
  await act(async () => {
    carbon!.click();
  });
  await settle();
  expect(picked).toHaveLength(1);
  expect(picked[0]?.id).toBe("gemini-4-carbon");
  expect(picked[0]?.effort).toBe("high");
});

test("QuickModelMenu deduplicates duplicate-email accounts, enables family-scoped built-in switch, and registers Add account opener", async () => {
  await loadQuickModelMenu();
  const { setAccountLabel, rememberAccountEmails } = await import("../../pages/shared/accountLabels");
  const { openAddAccount } = await import("./pickerOpeners");
  rememberAccountEmails({ "codex-login": "lucas@cmux.dev" });
  const container = installDom();
  const sets: (string | null)[] = [];
  const defaults: string[] = [];
  function MenuHost() {
    const [open, setOpen] = useState(false);
    const trigger = useRef<HTMLButtonElement | null>(null);
    return (
      <QuickModelMenu
        open={open}
        onOpenChange={setOpen}
        trigger={trigger}
        chip={{ "data-menu": "model", label: "Model", title: "Model" }}
        onMore={() => {}}
        menu={{
          models: [{ id: "sol", name: "Sol" }],
          current: "sol",
          onModel() {},
          routeLayout: "inline",
          account: {
            sessionId: "chat-1",
            family: "codex",
            accounts: {
              list: async () => ({
                family: "codex",
                active: "work-sub",
                scope: "family",
                builtins: { codex: { email: "lucas@cmux.dev", signedIn: true } },
                accounts: [
                  {
                    id: "chatgpt-dup",
                    name: "ChatGPT 2",
                    kind: "direct-subscription",
                    email: "lucas@cmux.dev",
                    signedIn: false,
                  },
                  {
                    id: "work-sub",
                    name: "Work Sub",
                    kind: "direct-subscription",
                    email: "work@acme.com",
                    signedIn: true,
                  },
                ],
              }),
              set: async (_sid, routeId) => {
                sets.push(routeId);
              },
              setDefault: async (family, routeId) => {
                defaults.push(`${family}:${routeId}`);
              },
              add: async () => {},
            },
          },
        }}
      >
        Model
      </QuickModelMenu>
    );
  }
  try {
    root = createRoot(container);
    await act(async () => {
      root!.render(<MenuHost />);
    });
    await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
    await settle();
    const accountItems = [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"].acpmux-quick-item')].filter(
      (el) => el.textContent === "lucas@cmux.dev" || el.textContent === "Work Sub" || el.textContent === "ChatGPT 2",
    );
    // Duplicate lucas@cmux.dev collapses into ONE row (not ChatGPT 2 + CLI login).
    expect(accountItems.map((el) => el.textContent)).toEqual(["lucas@cmux.dev", "Work Sub"]);
    // Built-in lucas@cmux.dev row is NOT disabled under scope: "family".
    expect(accountItems[0]!.hasAttribute("data-disabled")).toBe(false);
    await act(async () => accountItems[0]!.click());
    await settle();
    expect(sets).toEqual([null]);
    expect(defaults).toEqual(["codex:null"]);
    // Add account opener is registered in QuickModelMenu mode (non-dead UnsignedTopStrip).
    let openedAdd = false;
    await act(async () => {
      openedAdd = openAddAccount();
    });
    expect(openedAdd).toBe(true);
  } finally {
    setAccountLabel("codex-login", null);
    rememberAccountEmails({ "codex-login": null });
  }
});
