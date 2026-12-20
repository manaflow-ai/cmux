// The model button's menu as columns (QuickModelColumns.tsx): the rail, the models and the shown
// model's settings, with the account avatar in the search row's corner.
import { afterEach, expect, test } from "bun:test";
import React, { act, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { ChatAccounts, NewChatAccount, ChatAccountList } from "./chatAccounts";
import { menuSizeNames, useAccountList, type QuickFamily, type QuickModel } from "./quickModelMenuModel";
import { authText, type SessionAuth } from "./sessionAuth";
import { SignInContext, type SignIn } from "./signIn";
import { translate } from "./i18n";
import { settleReact } from "../../../test/support/domTeardown";
import { modelMenuHeight, modelMenuWidth, setModelMenuHeight, setModelMenuWidth, roomAround } from "./modelMenuWidth";

let QuickModelColumns: typeof import("./QuickModelColumns").QuickModelColumns;

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
/// A test's own layout for the next installDom: jsdom lays nothing out, so a test of the menu's measured
/// size fakes the boxes and the text widths it reads.
let fakeLayout: ((window: JSDOM["window"]) => void) | undefined;

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  const cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  dom.window.requestAnimationFrame = requestAnimationFrame;
  dom.window.cancelAnimationFrame = cancelAnimationFrame;
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "KeyboardEvent",
    "MutationObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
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
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame,
    cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  fakeLayout?.(dom.window);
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
  fakeLayout = undefined;
  setModelMenuWidth(undefined);
  setModelMenuHeight(undefined);
});

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

const model = (family: string, name: string, extra: Partial<QuickModel> = {}): QuickModel => ({
  id: `${family}-${name}`,
  name,
  family,
  ...extra,
});

const claude: QuickFamily = {
  id: "claude",
  name: "Claude",
  mark: "claude",
  accountFamily: "claude",
  models: [
    model("claude", "Opus", { efforts: ["low", "medium", "high"], canFast: true }),
    model("claude", "Haiku", { efforts: [] }),
  ],
  more: [model("claude", "Old")],
};
const codex: QuickFamily = {
  id: "codex",
  name: "Codex",
  mark: "codex",
  accountFamily: "codex",
  models: [
    model("codex", "Sol", { efforts: ["low", "high"], defaultEffort: "low", canFast: true }),
    model("codex", "Astra", { efforts: ["low", "medium", "high"], defaultEffort: "high" }),
  ],
  more: [],
};
const gemini: QuickFamily = {
  id: "gemini",
  name: "Gemini",
  accountFamily: "gemini",
  models: [model("gemini", "Pro", { disabled: true })],
  more: [],
  note: "Not installed",
  setUp() {},
};

type Calls = {
  picks: QuickModel[];
  efforts: string[];
  fast: boolean[];
  added: NewChatAccount[];
  open: boolean;
  logins: number;
  refreshes: number;
  /// The harness ids a terminal sign-in ran for (`ChatAccounts.logIn`, cmux#68911).
  terminalLogins: string[];
  /// The chat routes set (`ChatAccounts.set`) and the family defaults set (`setDefault`), in order.
  routes: (string | null)[];
  defaults: string[];
  listFamilyCalls: string[];
  recheckAuthCalls: number;
  launches: string[];
};

function Harness({
  calls,
  list,
  startEffort,
  auth,
  session = {},
}: {
  calls: Calls;
  list: QuickFamily[];
  startEffort: string;
  auth?: SessionAuth;
  session?: Session;
}) {
  // A pick that lands (session.landsPicks): the chat runs the picked model's harness from then on.
  const [landed, setLanded] = useState<QuickModel>();
  const own = landed?.family ?? session.family ?? "claude";
  const [open, setOpen] = useState(false);
  const [effort, setEffort] = useState(startEffort);
  const trigger = useRef<HTMLButtonElement | null>(null);
  calls.open = open;
  // The account readback must reflect successful writes, like the daemon.
  // A fixture that always returns the initial route cannot test a picker that reconciles its binding.
  const chatRoute = useRef<string | null | undefined>(undefined);
  const defaults = useRef(new Map<string, string | null>());
  const withBinding = (value: ChatAccountList, active: string | null | undefined, scope: string): ChatAccountList =>
    active === undefined ? value : { ...value, active: active ?? undefined, scope: active === null ? undefined : scope };
  const accounts: ChatAccounts = {
    list: async () =>
      withBinding(session.accounts ?? {
        accounts: [
          { id: "max", name: "Max", kind: "direct-subscription" },
          { id: "key", name: "Work key", kind: "direct-api-key" },
        ],
        active: "max",
        scope: "chat",
        family: "claude",
      }, chatRoute.current, "chat"),
    ...(session.listFamily
      ? {
          listFamily: async (family: string) => {
            calls.listFamilyCalls.push(family);
            const active = defaults.current.get(family);
            return withBinding(await session.listFamily!(family), active, "family");
          },
        }
      : {}),
    add: async (account) => {
      calls.added.push(account);
    },
    set: async (_sessionId, routeId) => {
      calls.routes.push(routeId);
      if (session.failSwitch) throw new Error("route.unavailable");
      chatRoute.current = routeId;
    },
    setDefault: async (family, routeId) => {
      calls.defaults.push(`${family}:${routeId}`);
      if (session.setDefault) await session.setDefault(family, routeId);
      if (session.failSwitch) throw new Error("route.unavailable");
      defaults.current.set(family, routeId);
    },
    ...(session.accountSignIn ? { signIn: session.accountSignIn } : {}),
    ...(session.terminalLogIn
      ? {
          logIn: async (harness: string) => {
            calls.terminalLogins.push(harness);
            return "opened" as const;
          },
        }
      : {}),
  };
  const picker = (
    <QuickModelColumns
      open={open}
      onOpenChange={setOpen}
      trigger={trigger}
      chip={{ "data-menu": "model", label: "Model", title: "Model" }}
      menu={{
        models: [],
        ...(landed
          ? { current: landed.id }
          : session.current === null
            ? {}
            : { current: session.current ?? "claude-Opus" }),
        ...(session.signIn ? { signIn: session.signIn } : {}),
        onModel() {},
        onModelEffort(_id, value) {
          calls.efforts.push(value);
        },
        inlineEffort: true,
        ...(auth
          ? {
              auth: {
                verdict: auth,
                onLogin: () => {
                  calls.logins += 1;
                },
                onRefresh: () => {
                  calls.refreshes += 1;
                },
              },
            }
          : {}),
        ...(session.noEffort
          ? {}
          : {
              effort: {
                levels: [
                  { id: "low", name: "Low" },
                  { id: "medium", name: "Medium", recommended: true },
                  { id: "high", name: "High" },
                  ...(startEffort === "ultracode" ? [{ id: "ultracode", name: "Ultracode" }] : []),
                ],
                current: effort,
                onPick(value) {
                  calls.efforts.push(value);
                  setEffort(value);
                },
              },
            }),
        // The session reports Fast later: the switch must show the pick before it does.
        fast: {
          checked: session.fastOn === true,
          onChange(on) {
            calls.fast.push(on);
          },
        },
        account: session.noSessionId
          ? { family: session.family ?? "claude", accounts }
          : { sessionId: "chat-1", accounts },
        search: {
          // A trailing level word names the level a match lands with, as the real search's does ("sol high").
          find: (query) => {
            const words = query.split(" ");
            const named = ["low", "medium", "high"].includes(words.at(-1) ?? "") ? words.pop() : undefined;
            const text = words.join(" ");
            return list.flatMap((family) =>
              [...family.models, ...family.more]
                .filter((row) => row.name.toLowerCase().includes(text))
                .map((row) => (named ? { ...row, effort: named } : row)),
            );
          },
          pick(row) {
            calls.picks.push(row);
          },
        },
        families: {
          list,
          current: own,
          onPick(row) {
            calls.picks.push(row);
            if (session.landsPicks) setLanded(row);
          },
          onLaunch(id) {
            calls.launches.push(id);
            return !session.refuseLaunch;
          },
          stars: { has: () => false, toggle() {} },
        },
        ...(session.setup ? { setup: session.setup } : {}),
      }}
      onMore={() => {}}
    >
      Model
    </QuickModelColumns>
  );
  if (!session.signInCtx) return picker;
  const ctx: SignIn = {
    signedOut: {},
    logIn() {},
    recheckAuth: () => {
      calls.recheckAuthCalls += 1;
    },
    ...session.signInCtx,
  };
  return <SignInContext.Provider value={ctx}>{picker}</SignInContext.Provider>;
}

/// The chat the menu opens on: its running model (null: the session has named none yet) and its Fast.
/// `family`: the harness it runs (the rail's current, "claude" by default); `accounts`: its route list;
/// `signIn`: the sign-in acpmux reports for it (`authSource`).
type Session = {
  current?: string | null;
  fastOn?: boolean;
  family?: string;
  accounts?: ChatAccountList;
  accountSignIn?: ChatAccounts["signIn"];
  listFamily?: (family: string) => Promise<ChatAccountList> | ChatAccountList;
  noSessionId?: boolean;
  noEffort?: boolean;
  failSwitch?: boolean;
  setDefault?: (family: string, routeId: string | null) => Promise<void>;
  signInCtx?: Partial<SignIn>;
  signIn?: string;
  landsPicks?: boolean;
  /// onLaunch refuses (a signed-out or unsupported harness): nothing starts.
  refuseLaunch?: boolean;
  /// The pane runs a harness's own login in a terminal (ChatAccounts.logIn).
  terminalLogIn?: boolean;
  setup?: { text: string; detail?: string; busy: boolean; actions: { label: string; run(): void }[] };
};

async function openMenu(
  list: QuickFamily[] = [claude, codex, gemini],
  startEffort = "medium",
  auth?: SessionAuth,
  session: Session = {},
) {
  const container = installDom();
  QuickModelColumns ??= (await import("./QuickModelColumns")).QuickModelColumns;
  const calls: Calls = {
    picks: [],
    efforts: [],
    fast: [],
    added: [],
    open: false,
    logins: 0,
    refreshes: 0,
    routes: [],
    defaults: [],
    terminalLogins: [],
    listFamilyCalls: [],
    recheckAuthCalls: 0,
    launches: [],
  };
  await act(async () => {
    root = createRoot(container);
    root.render(
      <Harness calls={calls} list={list} startEffort={startEffort} session={session} {...(auth ? { auth } : {})} />,
    );
  });
  await act(async () => container.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  return calls;
}

test("a Chief tab hides the account footer only while that tab owns the picker", async () => {
  const chief: QuickFamily = {
    id: "chief",
    name: "Chief",
    accountFamily: "chief",
    models: [],
    more: [],
    note: "Your Chief picks its own model.",
  };
  await openMenu([claude, chief, codex]);
  expect(profileFooter()).not.toBeNull();
  await click(tab("Chief"));
  expect(popup().textContent).toContain(chief.note!);
  expect(popup().querySelector(".acpmux-cols-profile-foot")).toBeNull();
  await click(tab("Codex"));
  expect(profileFooter()).not.toBeNull();
});

const popup = () => document.querySelector<HTMLElement>(".acpmux-cols")!;
// Accounts render inline inside the model picker frame; Add account opens Settings > Models.
const profileFooter = () => popup().querySelector<HTMLElement>(".acpmux-cols-profile-bar");
const accountsPanel = () => popup().querySelector<HTMLElement>(".acpmux-cols-accounts");
const goBack = () => click(popup().querySelector<HTMLElement>(".acpmux-cols-back")!);
const tabs = () => [...popup().querySelectorAll<HTMLElement>(".acpmux-cols-tab[role=tab]")];
const tab = (name: string) => tabs().find((node) => node.getAttribute("aria-label") === name)!;
const rows = () => [...popup().querySelectorAll<HTMLElement>("[role=listbox] [role=option]")];
const row = (name: string) => rows().find((node) => node.querySelector(".acpmux-cols-name")?.textContent === name)!;
const tune = () => popup().querySelector<HTMLElement>(".acpmux-cols-tune")!;
const levels = () =>
  [...tune().querySelectorAll<HTMLElement>("[role=radio]")].map((node) => ({
    name: node.querySelector(".acpmux-cols-name")?.textContent,
    checked: node.getAttribute("aria-checked") === "true",
  }));
/// Levels drawn disabled. The column lists only the shown model's own levels (the person, 2026-12-14:
/// "we should just not show it in the reasoning, if it is not an available effort to pick"), so none.
const offLevels = () =>
  [...tune().querySelectorAll<HTMLElement>("[role=radio][aria-disabled=true]")].map(
    (node) => node.querySelector(".acpmux-cols-name")?.textContent,
  );
const fastSwitch = () => tune().querySelector<HTMLElement>("[role=switch]")!;
const press = async (key: string) => {
  await act(async () => {
    popup()
      .querySelector(".acpmux-cols-frame")!
      .dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true }));
  });
  await settle();
};
const click = async (node: HTMLElement) => {
  await act(async () => node.click());
  await settle();
};
/// The app links the page opens from now on (openAppLink clicks an anchor that bubbles to window), held back
/// from jsdom's navigation.
const watchLinks = () => {
  const opened: string[] = [];
  window.addEventListener("click", (event) => {
    const link = event.composedPath().find((node) => node instanceof window.HTMLAnchorElement);
    if (!link) return;
    opened.push((link as HTMLAnchorElement).href);
    event.preventDefault();
  });
  return opened;
};

// Chromium's scroll methods return a Promise (Chrome 158, CEF 159). The rail's reveal effect returned it,
// React called it as the effect's cleanup on the next tab or on unmount, and the pane's boundary reloaded
// the page: a New Tab Send that unmounts the picker reloaded the New Tab page.
test("a scrollIntoView that returns a Promise never breaks a tab change or the menu's unmount", async () => {
  fakeLayout = (window) => {
    window.Element.prototype.scrollIntoView = function () {
      return Promise.resolve();
    } as unknown as Element["scrollIntoView"];
  };
  await openMenu();
  await click(tab("Codex"));
  // The first tab's effect ran before a tab was highlighted; this second change runs the Codex tab's cleanup.
  await click(tab("Claude"));
  expect(tab("Claude").hasAttribute("data-hl")).toBe(true);
  await act(async () => root!.unmount());
  root = undefined;
});

// An empty Starred tab has no model, so no account: its footer draws a plain person ring placeholder,
// not an interactive button.
test("the Starred tab is always first; an empty one draws a plain person ring placeholder in the footer", async () => {
  await openMenu();
  expect(tabs()[0]!.getAttribute("aria-label")).toBe("Starred");
  await click(tabs()[0]!);
  expect(popup().querySelector(".acpmux-cols-note")?.textContent).toBe("No starred models");
  const foot = popup().querySelector(".acpmux-cols-profile-foot")!;
  expect(foot).not.toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-icon[data-empty] svg")).not.toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-divider")).toBeNull();
  expect(foot.querySelector("button")).toBeNull();
});

// Lucas 2026-11-28: an unstar changed the menu's size. Starred leads the rail, so a star on or off
// reordered the names its size is keyed on, and the menu measured again mid-change.
test("a star on or off never changes the names the menu's size is measured from", () => {
  const starredOf = (...models: QuickModel[]): QuickFamily => ({
    id: "starred",
    name: "Starred",
    starred: true,
    models,
    more: [],
  });
  const rail = [claude, codex, gemini];
  const none = menuSizeNames(rail);
  expect(menuSizeNames([starredOf(codex.models[1]!, claude.models[0]!), ...rail])).toEqual(none);
  expect(menuSizeNames([starredOf(claude.models[0]!), ...rail])).toEqual(none);
});

// Lucas 2026-11-28: a starred model of another harness moved the menu to that harness's tab as the
// switch landed, and the picked row flew in from the search row.
test("a starred model of another harness keeps Starred as its switch lands", async () => {
  const starred: QuickFamily = {
    id: "starred",
    name: "Starred",
    starred: true,
    models: [model("claude", "Opus"), model("codex", "Astra", { efforts: ["low", "high"] })],
    more: [],
  };
  const calls = await openMenu([starred, claude, codex, gemini], "medium", undefined, { landsPicks: true });
  await click(tab("Starred"));
  await click(row("Astra"));
  expect(calls.picks.at(-1)?.id).toBe("codex-Astra");
  expect(tab("Starred").getAttribute("aria-selected")).toBe("true");
  expect(rows().map((node) => node.querySelector(".acpmux-cols-name")?.textContent)).toEqual(["Opus", "Astra"]);
  expect(popup().querySelector("[data-flipping]")).toBeNull();
});

test("the running model shows its session levels, lowest first, with the current one checked", async () => {
  await openMenu();
  expect(row("Opus").hasAttribute("data-hl")).toBe(true);
  expect(levels()).toEqual([
    { name: "Low", checked: false },
    { name: "Medium", checked: true },
    { name: "High", checked: false },
  ]);
});

test("a model with no levels says None under Reasoning", async () => {
  await openMenu();
  await press("ArrowDown");
  expect(row("Haiku").hasAttribute("data-hl")).toBe(true);
  expect(popup().querySelector(".acpmux-cols-tune-head")?.textContent).toBe("Reasoning");
  // A level row's type and place, muted (Lucas 2026-11-25: None at the size of Low), never a note's.
  const none = tune().querySelector(".acpmux-cols-none");
  expect(none?.textContent).toBe("None");
  expect(none?.classList.contains("acpmux-cols-row")).toBe(true);
  expect(none?.classList.contains("acpmux-cols-note")).toBe(false);
  expect(none?.getAttribute("aria-disabled")).toBe("true");
});

test("the models column is one plain list, Legacy models last, and Reasoning heads a column beside the search row", async () => {
  await openMenu();
  const list = popup().querySelector<HTMLElement>("[role=listbox]")!;
  // No caption names the tab ("Claude Code") or its Legacy models (standup 2026-11-12).
  expect(list.querySelector(".acpmux-cols-caption")).toBeNull();
  expect(rows().at(-1)?.querySelector(".acpmux-cols-name")?.textContent).toBe("Old");
  // The effort column runs up to the search row: both are the body's own, the models are not.
  const body = popup().querySelector<HTMLElement>(".acpmux-cols-body")!;
  expect(body.querySelector(":scope > .acpmux-cols-search")).not.toBeNull();
  expect(body.querySelector(":scope > .acpmux-cols-tune")).toBe(tune());
  expect(list.parentElement?.classList.contains("acpmux-cols-lists")).toBe(true);
  // Reasoning heads the column from the search row, so the line under that row runs on under it.
  const head = body.querySelector<HTMLElement>(":scope > .acpmux-cols-tune-head")!;
  expect(head.textContent).toBe("Reasoning");
  expect(head.nextElementSibling).toBe(tune());
  // The levels scroll on their own; Fast stays fixed under them, at the column's bottom.
  expect(tune().querySelector("[role=radio]")?.closest(".acpmux-cols-tune-scroll")).not.toBeNull();
  expect(fastSwitch().closest(".acpmux-cols-tune-foot")).not.toBeNull();
  expect(fastSwitch().closest(".acpmux-cols-tune-scroll")).toBeNull();
});

for (const [fontSize, room] of [
  [13, 900],
  [20, 900],
  [20, 300],
  [13, 300],
] as const) {
  test(`a width drag stops at 318px within ${room}px of room at ${fontSize}px type`, async () => {
    fakeLayout = (window) => {
      const column = window.document.getElementById("root")!;
      column.classList.add("acpmux-main");
      column.getBoundingClientRect = () => ({ left: 0, right: room + 10, width: room + 10 }) as DOMRect;
      Object.defineProperty(window, "innerWidth", { value: 1200 });
    };
    await openMenu();
    const menu = popup();
    menu.style.fontSize = `${fontSize}px`;
    menu.style.setProperty("--acpmux-cols-min-width", "28.5em");
    // The menu opens no wider than its room.
    const open = Math.min(700, room);
    menu.getBoundingClientRect = () => ({ left: 5, right: 5 + open, width: open }) as DOMRect;
    menu.parentElement!.getBoundingClientRect = () => ({ left: 5 }) as DOMRect;
    const grip = menu.querySelector<HTMLElement>(".acpmux-cols-resize")!;
    const direction = grip.dataset.edge === "start" ? -1 : 1;
    // The chip-aligned edge stays pinned; only the opposite edge moves.
    if (direction === -1)
      menu.getBoundingClientRect = () => ({ left: room + 5 - open, right: room + 5, width: open }) as DOMRect;
    await act(async () => {
      grip.dispatchEvent(new dom!.window.MouseEvent("pointerdown", { bubbles: true, button: 0, clientX: 500 }));
      grip.dispatchEvent(new dom!.window.MouseEvent("pointermove", { buttons: 1, clientX: 500 - direction * 1000 }));
      grip.dispatchEvent(new dom!.window.MouseEvent("pointerup", { clientX: 500 - direction * 1000 }));
    });
    // A pane narrower than the floor has no narrower width to keep: the menu stays as it opened,
    // as wide as its room, and the person's kept width is left alone.
    if (room < 318) {
      expect(menu.style.width).toBe("");
      expect(modelMenuWidth()).toBeUndefined();
    } else {
      expect(menu.style.width).toContain("318px");
      expect(modelMenuWidth()).toBe(318);
    }
    expect(modelMenuHeight()).toBeUndefined();
    expect(menu.style.minWidth).toContain(`${room}px`);
    await click(document.querySelector<HTMLButtonElement>("button[data-menu='model']")!);
    await click(document.querySelector<HTMLButtonElement>("button[data-menu='model']")!);
    expect(popup().style.minWidth).toContain(`${room}px`);
    await click(tab("Codex"));
    expect(popup().style.minWidth).toContain(`${room}px`);
  });
}

// New Tab's model chip has end padding on its wrapper (newtab/screen.css). At a zoomed density the
// rects are 1.2x the computed padding; the wrapper still hugs the chip, so the menu grows from the end.
test("a zoomed wrapper with end padding still hugs the chip, so the grip is on the start", async () => {
  fakeLayout = (window) => {
    const body = window.document.body;
    body.style.display = "flex";
    body.style.justifyContent = "flex-end";
    body.getBoundingClientRect = () => ({ left: 0, right: 900, width: 900 }) as DOMRect;
    const wrapper = window.document.getElementById("root")!;
    wrapper.style.width = "410px";
    wrapper.style.paddingRight = "10px";
    wrapper.getBoundingClientRect = () => ({ left: 396, right: 900, width: 504 }) as DOMRect;
    const box = window.HTMLElement.prototype.getBoundingClientRect;
    window.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.matches("button[data-menu='model']"))
        return { left: 396, right: 888, top: 500, bottom: 520, width: 492, height: 20 } as DOMRect;
      return box.call(this);
    };
  };
  await openMenu();
  expect(popup().querySelector<HTMLElement>(".acpmux-cols-resize-corner")!.dataset.edge).toBe("start");
});

for (const fromEnd of [false, true]) {
  for (const fromTop of [false, true]) {
    test(`the corner resizes both axes and resets them (end ${fromEnd}, top ${fromTop})`, async () => {
      fakeLayout = (window) => {
        const root = window.document.getElementById("root")!;
        if (fromEnd) {
          root.style.display = "flex";
          root.style.justifyContent = "flex-end";
          root.getBoundingClientRect = () => ({ left: 0, right: 900, width: 900 }) as DOMRect;
        }
        const box = window.HTMLElement.prototype.getBoundingClientRect;
        window.HTMLElement.prototype.getBoundingClientRect = function () {
          if (this.matches("button[data-menu='model']")) {
            const top = fromTop ? 500 : 20;
            return { left: 200, right: 600, top, bottom: top + 20, width: 400, height: 20 } as DOMRect;
          }
          return box.call(this);
        };
      };
      await openMenu();
      const menu = popup();
      const frame = menu.querySelector<HTMLElement>(".acpmux-cols-frame")!;
      menu.getBoundingClientRect = () =>
        ({
          left: 200,
          right: 600,
          top: 100,
          bottom: 400,
          width: 400,
          height: Number.parseFloat(frame.style.height) || 300,
        }) as DOMRect;
      frame.getBoundingClientRect = () => ({ height: 300 }) as DOMRect;
      menu.parentElement!.getBoundingClientRect = () => ({ left: 200, top: 100 }) as DOMRect;
      const grip = menu.querySelector<HTMLElement>(".acpmux-cols-resize-corner")!;
      expect(grip).not.toBeNull();
      expect(grip.dataset.edge).toBe(fromEnd ? "start" : "end");
      expect(grip.dataset.side).toBe(fromTop ? "top" : "bottom");
      const drag = async (delta: number, end: "pointerup" | "pointercancel") => {
        await act(async () => {
          grip.dispatchEvent(
            new dom!.window.MouseEvent("pointerdown", { bubbles: true, button: 0, clientX: 500, clientY: 500 }),
          );
          grip.dispatchEvent(
            new dom!.window.MouseEvent("pointermove", {
              buttons: 1,
              clientX: 500 + delta * (fromEnd ? -1 : 1),
              clientY: 500 + delta * (fromTop ? -1 : 1),
            }),
          );
          grip.dispatchEvent(new dom!.window.MouseEvent(end));
        });
      };
      await drag(60, "pointerup");
      expect(modelMenuWidth()).toBe(460);
      expect(modelMenuHeight()).toBe(360);
      expect(grip.hasAttribute("data-dragging")).toBe(false);
      await drag(-1000, "pointercancel");
      expect(modelMenuWidth()).toBe(318);
      expect(modelMenuHeight()).toBe(160);
      await act(async () =>
        grip.dispatchEvent(new dom!.window.MouseEvent("pointermove", { clientX: 2000, clientY: 2000 })),
      );
      expect(modelMenuWidth()).toBe(318);
      expect(modelMenuHeight()).toBe(160);
      await act(async () => grip.dispatchEvent(new dom!.window.MouseEvent("dblclick", { bubbles: true })));
      expect(modelMenuWidth()).toBeUndefined();
      expect(modelMenuHeight()).toBeUndefined();
    });
  }
}

test("the height edge changes only height", async () => {
  await openMenu();
  const menu = popup();
  const frame = menu.querySelector<HTMLElement>(".acpmux-cols-frame")!;
  menu.getBoundingClientRect = () => ({ left: 5, right: 405, top: 5, bottom: 305, width: 400, height: 300 }) as DOMRect;
  frame.getBoundingClientRect = () => ({ height: 300 }) as DOMRect;
  menu.parentElement!.getBoundingClientRect = () => ({ left: 5, top: 5 }) as DOMRect;
  const grip = menu.querySelector<HTMLElement>(".acpmux-cols-resize-y")!;
  const direction = grip.dataset.edge === "top" ? -1 : 1;
  await act(async () => {
    grip.dispatchEvent(new dom!.window.MouseEvent("pointerdown", { bubbles: true, button: 0, clientY: 500 }));
    grip.dispatchEvent(new dom!.window.MouseEvent("pointermove", { buttons: 1, clientY: 500 + direction * 60 }));
    grip.dispatchEvent(new dom!.window.MouseEvent("pointerup"));
  });
  expect(modelMenuHeight()).toBe(360);
  expect(modelMenuWidth()).toBeUndefined();
});

// A mouse press has no implicit pointer capture: let go over another window, or after the window
// lost focus mid-drag, the page hears no pointerup. The window's blur, or the first move with no
// button down, ends the drag where it is; later moves resize nothing.
for (const ending of ["the window's blur", "a move with no button down"] as const) {
  test(`a height drag ends on ${ending}`, async () => {
    await openMenu();
    const menu = popup();
    const frame = menu.querySelector<HTMLElement>(".acpmux-cols-frame")!;
    menu.getBoundingClientRect = () =>
      ({ left: 5, right: 405, top: 5, bottom: 305, width: 400, height: 300 }) as DOMRect;
    frame.getBoundingClientRect = () => ({ height: 300 }) as DOMRect;
    menu.parentElement!.getBoundingClientRect = () => ({ left: 5, top: 5 }) as DOMRect;
    const grip = menu.querySelector<HTMLElement>(".acpmux-cols-resize-y")!;
    const direction = grip.dataset.edge === "top" ? -1 : 1;
    const move = (y: number, buttons: number) =>
      grip.dispatchEvent(new dom!.window.MouseEvent("pointermove", { buttons, clientY: 500 + direction * y }));
    await act(async () => {
      grip.dispatchEvent(new dom!.window.MouseEvent("pointerdown", { bubbles: true, button: 0, clientY: 500 }));
      move(60, 1);
    });
    expect(grip.hasAttribute("data-dragging")).toBe(true);
    await act(async () => {
      if (ending === "the window's blur") {
        // An element's blur is no end: only the window's own.
        grip.dispatchEvent(new dom!.window.FocusEvent("blur"));
        expect(grip.hasAttribute("data-dragging")).toBe(true);
        dom!.window.dispatchEvent(new dom!.window.FocusEvent("blur"));
      } else move(60, 0);
    });
    expect(grip.hasAttribute("data-dragging")).toBe(false);
    expect(modelMenuHeight()).toBe(360);
    await act(async () => move(120, 1));
    expect(modelMenuHeight()).toBe(360);
  });
}

test("a kept height sizes the menu, and a double-click on the edge away from the chip goes back", async () => {
  setModelMenuHeight(300);
  try {
    await openMenu();
    const frame = popup().querySelector<HTMLElement>(".acpmux-cols-frame")!;
    expect(frame.style.height).toContain("300px");
    // The height grip sits on the edge away from the chip: the top or the bottom one.
    const grip = popup().querySelector<HTMLElement>(".acpmux-cols-resize-y")!;
    expect(["top", "bottom"]).toContain(grip.dataset.edge!);
    await act(async () => {
      grip.dispatchEvent(new dom!.window.MouseEvent("dblclick", { bubbles: true }));
    });
    await settle();
    expect(modelMenuHeight()).toBeUndefined();
    expect(frame.style.height).toBe("");
  } finally {
    setModelMenuHeight(undefined);
  }
});

// The fake layout: each level row 28 px tall, the search row (and the Reasoning heading in it) 41 px,
// a provider caption 22 px, the Fast footer 37 px, the scrolling part 4 px padding above and below, a
// 1 px line on the column's top; each character 7 px wide. Nothing else is drawn outside the columns.
const ROW = 28;
const HEAD = 41;
const FOOT = 37;
const PAD = 4;
const LINE = 1;
const CHAR = 7;
function installFakeLayout(window: JSDOM["window"]) {
  const style = window.document.createElement("style");
  style.textContent = `
    .acpmux-cols-tune-scroll { padding: ${PAD}px; }
    .acpmux-cols-tune { border-top: ${LINE}px solid black; }
    .acpmux-cols-row { padding: 0 8px; }
    .acpmux-cols-tune-head { padding: 0 12px; }
    .acpmux-cols { font-size: 13px; }
    .acpmux-cols-lists { grid-template-columns: 48px 200px; }
    .acpmux-cols-body { grid-template-columns: 250px 120px; }
  `;
  window.document.head.append(style);
  const box = (height: number, width: number) => ({
    x: 0,
    y: 0,
    top: 0,
    left: 0,
    bottom: height,
    right: width,
    width,
    height,
    toJSON() {},
  });
  const proto = window.HTMLElement.prototype;
  proto.getBoundingClientRect = function (this: HTMLElement) {
    const has = (name: string) => this.classList.contains(name);
    if (has("acpmux-cols-tune-head")) return box(HEAD, 120) as DOMRect;
    if (has("acpmux-cols-tune-foot")) return box(FOOT, 120) as DOMRect;
    if (has("acpmux-cols-caption")) return box(22, 120) as DOMRect;
    if (has("acpmux-cols-row")) return box(ROW, 100) as DOMRect;
    if (has("acpmux-cols-check")) return box(14, 14) as DOMRect;
    if (has("acpmux-cols-switch")) return box(16, 28) as DOMRect;
    if (has("acpmux-cols-tune")) return box(300, 120) as DOMRect;
    if (has("acpmux-cols-list")) return box(300, 200) as DOMRect;
    if (has("acpmux-cols-frame") || has("acpmux-cols-body")) return box(400, 400) as DOMRect;
    return box(0, 0) as DOMRect;
  };
  Object.defineProperty(proto, "clientWidth", {
    configurable: true,
    get(this: HTMLElement) {
      return this.classList.contains("acpmux-cols-row") ? 100 : 0;
    },
  });
  window.HTMLCanvasElement.prototype.getContext = (() => ({
    font: "",
    measureText: (text: string) => ({ width: text.length * CHAR }),
  })) as unknown as HTMLCanvasElement["getContext"];
}

test("the default height is one fixed height: six levels and Fast, whatever model or tab shows", async () => {
  // Lucas 2026-11-12: "a default fixed height", never one that follows the model. The chat runs Opus
  // (three levels); a seven-level model elsewhere and a model routed through eight providers change
  // nothing.
  const wide = model("codex", "Wide", { efforts: ["none", "minimal", "low", "medium", "high", "xhigh", "max"] });
  const routes = ["Anthropic", "Bedrock", "Vertex", "OpenRouter", "Azure", "Groq", "Together", "Fireworks"];
  const routed = model("claude", "Routed", {
    efforts: ["low", "high"],
    offers: routes.map((provider) => ({ ...model("claude", `Routed-${provider}`), provider })),
  });
  fakeLayout = installFakeLayout;
  await openMenu([
    { ...claude, models: [...claude.models, routed] },
    { ...codex, models: [...codex.models, wide] },
    gemini,
  ]);
  const frame = popup().querySelector<HTMLElement>(".acpmux-cols-frame")!;
  const fixed = HEAD + LINE + 2 * PAD + 6 * ROW + FOOT;
  expect(Number(frame.dataset.fitHeight)).toBe(fixed);
  await click(tab("Codex"));
  await click(row("Wide"));
  expect(Number(frame.dataset.fitHeight)).toBe(fixed);
});

test("the same default height in a chat on a model with no levels and no Fast", async () => {
  const bare = { ...claude, models: [model("claude", "Haiku", { efforts: [] })], more: [] };
  fakeLayout = installFakeLayout;
  await openMenu([bare, gemini]);
  const frame = popup().querySelector<HTMLElement>(".acpmux-cols-frame")!;
  expect(Number(frame.dataset.fitHeight)).toBe(HEAD + LINE + 2 * PAD + 6 * ROW + FOOT);
});

test("by default the Reasoning column is as wide as its widest row, Extra High whole with its check", async () => {
  const opus = model("claude", "Opus", { efforts: ["low", "medium", "high", "xhigh", "max"], canFast: true });
  fakeLayout = installFakeLayout;
  await openMenu([{ ...claude, ultracode: true, models: [opus, ...claude.models.slice(1)] }, codex, gemini]);
  const body = popup().querySelector<HTMLElement>(".acpmux-cols-body")!;
  const fit = Number(body.dataset.tuneFit);
  // The room around a row's text: the column's 120 px less the row's 100 px content box, plus its padding.
  const row = popup().querySelector<HTMLElement>(".acpmux-cols-tune .acpmux-cols-row")!;
  const rowStyle = getComputedStyle(row);
  const padding = 120 - (100 - Number.parseFloat(rowStyle.paddingLeft) - Number.parseFloat(rowStyle.paddingRight));
  const gap = Number.parseFloat(rowStyle.columnGap) || 0;
  const extraHigh = "Extra High".length * CHAR + gap + 14 + padding;
  expect(fit).toBe(Math.ceil(extraHigh + 2));
  // Wider than the Reasoning heading, Ultracode and Fast with its switch.
  expect(fit).toBeGreaterThan("Reasoning".length * CHAR + 24);
  expect(fit).toBeGreaterThan("Ultracode".length * CHAR + gap + 14 + padding);
  expect(fit).toBeGreaterThan("Fast".length * CHAR + gap + 28 + padding);
});

test("an open menu keeps its size when names and levels change under it, and measures them at the next opening (cmux#83634)", async () => {
  // A catalog landing, a pick the session answers with other levels, or a provider list arriving while the
  // menu is open re-measured it and the open menu changed size under the pointer.
  fakeLayout = installFakeLayout;
  const calls = await openMenu();
  const sizes = () => ({
    width: popup().style.width,
    tuneFit: popup().querySelector<HTMLElement>(".acpmux-cols-body")!.dataset.tuneFit,
    fitHeight: popup().querySelector<HTMLElement>(".acpmux-cols-frame")!.dataset.fitHeight,
  });
  const opened = sizes();
  expect(opened.width).toContain("em");
  expect(Number(opened.tuneFit)).toBeGreaterThan(0);
  const longName = "A Much Longer Model Name Than Any Other Model";
  const routed = model("claude", "Routed", {
    efforts: ["low", "high"],
    offers: ["Anthropic", "A Provider With A Very Long Name"].map((provider) => ({
      ...model("claude", `Routed-${provider}`),
      provider,
    })),
  });
  const grown = [{ ...claude, models: [...claude.models, routed, model("claude", longName)] }, codex, gemini];
  await act(async () => {
    root!.render(<Harness calls={calls} list={grown} startEffort="medium" />);
  });
  await settle();
  await press("ArrowDown");
  await press("ArrowDown");
  expect(calls.open).toBe(true);
  expect(sizes()).toEqual(opened);
  // The next opening measures the longer name and the provider.
  await press("Escape");
  expect(calls.open).toBe(false);
  await act(async () => document.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  const reopened = sizes();
  expect(Number.parseFloat(reopened.width.replace(/^min\(/, ""))).toBeGreaterThan(
    Number.parseFloat(opened.width.replace(/^min\(/, "")),
  );
  expect(Number(reopened.tuneFit)).toBeGreaterThan(Number(opened.tuneFit));
});

test("arrows move the highlight without landing; Return lands it and closes", async () => {
  const calls = await openMenu();
  await press("ArrowDown");
  expect(calls.picks).toHaveLength(0);
  await press("Enter");
  expect(calls.picks.map((pick) => pick.id)).toEqual(["claude-Haiku"]);
  expect(calls.open).toBe(false);
});

const chip = () => document.querySelector<HTMLButtonElement>("button[data-menu='model']")!;

// https://github.com/manaflow-ai/cmux/issues/50998: "the model picker should not disappear until i click
// outside of it... even as i adjust the model or the reasoning or the account... or fast". Every control
// in the menu keeps it open; a press outside it or Escape closes it.
test("a click on a model lands it and keeps the menu open", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  await click(row("Sol"));
  expect(calls.open).toBe(true);
  expect(calls.picks.map((pick) => pick.id)).toEqual(["codex-Sol"]);
  expect(row("Sol").getAttribute("aria-selected")).toBe("true");
  // The chip closes it; the close lands nothing more.
  await click(chip());
  expect(calls.open).toBe(false);
  expect(calls.picks).toHaveLength(1);
});

test("a click on a level lands it and keeps the menu open", async () => {
  const calls = await openMenu();
  await click([...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!);
  expect(calls.efforts).toEqual(["high"]);
  expect(calls.open).toBe(true);
  expect(levels().find((level) => level.checked)?.name).toBe("High");
});

test("a click on a level of another model lands both and keeps the menu open", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  // The arrows show Astra's levels without landing it; a click on one lands Astra at that level.
  await press("ArrowDown");
  expect(calls.picks).toHaveLength(0);
  await click([...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!);
  expect(calls.picks.map((pick) => [pick.id, pick.effort])).toEqual([["codex-Astra", "high"]]);
  expect(calls.open).toBe(true);
});

test("the Fast switch flips in place and keeps the menu open", async () => {
  const calls = await openMenu();
  await click(fastSwitch());
  expect(calls.fast).toEqual([true]);
  expect(calls.open).toBe(true);
});

test("a model, a level, Fast, a star, the search and a rail tab in one opening all keep it open", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  await click(row("Sol"));
  await click([...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!);
  await click(fastSwitch());
  await click(row("Sol").querySelector<HTMLElement>(".acpmux-cols-star")!);
  await click(tab("Claude"));
  await search("op");
  await search("");
  expect(calls.open).toBe(true);
  expect(calls.picks.map((pick) => [pick.id, pick.effort, !!pick.fast])).toEqual([
    ["codex-Sol", "low", false],
    ["codex-Sol", "high", false],
    ["codex-Sol", "high", true],
  ]);
  // Escape closes it.
  await press("Escape");
  expect(calls.open).toBe(false);
});

test("a level picked on one model carries to the next model clicked, and a click again on a pick keeps it", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  await click(row("Sol"));
  const high = [...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!;
  await click(high);
  // Sol again: it keeps High, and nothing lands again.
  await click(row("Sol"));
  expect(calls.picks).toHaveLength(2);
  expect(levels().find((level) => level.checked)?.name).toBe("High");
  // Astra has High: it takes the level just picked, not the chat's Medium or its own default.
  await click(row("Astra"));
  expect(levels().find((level) => level.checked)?.name).toBe("High");
  expect(calls.picks.at(-1)).toMatchObject({ id: "codex-Astra", effort: "high" });
  expect(calls.open).toBe(true);
});

test("the running model clicked after another pick in the same opening lands it back", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  await click(row("Sol"));
  await click(tab("Claude"));
  await click(row("Opus"));
  expect(calls.picks.map((pick) => pick.id)).toEqual(["codex-Sol", "claude-Opus"]);
  expect(calls.open).toBe(true);
});

test("a picked model keeps the chat's level when it has it, else takes its recommended one", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  // The chat is on Medium: Sol has no Medium (Astra's, not listed for Sol), so it takes its recommended Low.
  await click(row("Sol"));
  expect(levels()).toEqual([
    { name: "Low", checked: true },
    { name: "High", checked: false },
  ]);
  expect(offLevels()).toEqual([]);
  expect(calls.picks[0]).toMatchObject({ id: "codex-Sol", effort: "low" });
  // Astra has Medium: it keeps it.
  await click(row("Astra"));
  expect(levels().find((level) => level.checked)?.name).toBe("Medium");
  expect(calls.picks).toHaveLength(2);
  expect(calls.picks[1]).toMatchObject({ id: "codex-Astra", effort: "medium" });
});

// #48444: "i switch the reasoning and then it switches my model in the picker". Model, level and
// Fast are independent: a level never lands a model the person did not pick, and a model pick keeps
// the chat's level (or the nearest one it has) and its Fast.
test("a chat whose session names no model yet sends a level to the session, never the first row's model", async () => {
  const calls = await openMenu(undefined, "medium", undefined, { current: null });
  expect(row("Opus").hasAttribute("data-hl")).toBe(false);
  expect(levels().find((level) => level.checked)?.name).toBe("Medium");
  await click([...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!);
  expect(calls.efforts).toEqual(["high"]);
  expect(calls.picks).toHaveLength(0);
});

test("a picked model without the chat's level takes the nearest one, not its own default", async () => {
  const terra = model("codex", "Terra", { efforts: ["low", "medium"], defaultEffort: "low" });
  const calls = await openMenu([claude, { ...codex, models: [...codex.models, terra] }, gemini], "high");
  await click(tab("Codex"));
  await click(row("Terra"));
  expect(calls.picks[0]).toMatchObject({ id: "codex-Terra", effort: "medium" });
});

// cmux#74125: Claude Code on High, then back from another harness: a model of that other harness
// comes back on its own last level (acpmux's saved start level), never the chat's.
test("another harness's model lands on that harness's own last level, not the chat's (cmux#74125)", async () => {
  const calls = await openMenu([claude, { ...codex, startEffort: "low" }, gemini], "high");
  await click(tab("Codex"));
  await click(row("Astra"));
  expect(calls.picks[0]).toMatchObject({ id: "codex-Astra", effort: "low" });
  // A level picked in this opening still wins.
  await click([...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "Medium")!);
  expect(calls.picks.at(-1)).toMatchObject({ id: "codex-Astra", effort: "medium" });
});

test("a picked model keeps the chat's Fast where it runs Fast", async () => {
  const calls = await openMenu(undefined, "medium", undefined, { fastOn: true });
  await click(tab("Codex"));
  // Sol runs Fast: its column shows the chat's Fast, and the pick lands it with Fast on.
  expect(fastSwitch().getAttribute("aria-checked")).toBe("true");
  await click(row("Sol"));
  expect(calls.picks[0]).toMatchObject({ id: "codex-Sol", fast: true });
  // Astra has no Fast: it lands without it.
  await click(row("Astra"));
  expect(calls.picks[1]!.id).toBe("codex-Astra");
  expect(calls.picks[1]!.fast).toBeFalsy();
  // Neither pick touched the session's own Fast or level.
  expect(calls.fast).toEqual([]);
  expect(calls.efforts).toEqual([]);
});

// Review of #48444: Fast switched off on a model only shown landed that model and left Fast on.
test("Fast off on a model only shown lands nothing, and its pick lands it with the chat's Fast off", async () => {
  const sonnet = model("claude", "Sonnet", { efforts: ["low", "medium", "high"], canFast: true });
  const calls = await openMenu(
    [{ ...claude, models: [...claude.models, sonnet] }, codex, gemini],
    "medium",
    undefined,
    { fastOn: true },
  );
  await press("ArrowDown");
  await press("ArrowDown");
  expect(row("Sonnet").hasAttribute("data-hl")).toBe(true);
  expect(fastSwitch().getAttribute("aria-checked")).toBe("true");
  await click(fastSwitch());
  expect(fastSwitch().getAttribute("aria-checked")).toBe("false");
  expect(calls.picks).toHaveLength(0);
  expect(calls.fast).toEqual([]);
  await click(row("Sonnet"));
  expect(calls.picks).toHaveLength(1);
  expect(calls.picks[0]!.fast).toBeFalsy();
  expect(calls.fast).toEqual([false]);
});

test("a chat on Ultracode carries Extra High to a model that has it", async () => {
  const nova = model("codex", "Nova", { efforts: ["low", "high", "xhigh"], defaultEffort: "low" });
  const calls = await openMenu([claude, { ...codex, models: [...codex.models, nova] }, gemini], "ultracode");
  await click(tab("Codex"));
  await click(row("Nova"));
  expect(calls.picks[0]).toMatchObject({ id: "codex-Nova", effort: "xhigh" });
});

test("a Claude Code model shown but not picked lists Ultracode, and its pick lands it", async () => {
  // Lucas 2026-11-11: Ultracode showed only once the model was picked. Its harness offers it on every
  // model that runs Extra High (QuickFamily.ultracode), so a highlighted model lists it too.
  const sonnet = model("claude", "Sonnet", { efforts: ["low", "high", "xhigh"], defaultEffort: "high" });
  const nova = model("codex", "Nova", { efforts: ["low", "high", "xhigh"], defaultEffort: "low" });
  const calls = await openMenu(
    [
      { ...claude, ultracode: true, models: [...claude.models, sonnet] },
      { ...codex, models: [...codex.models, nova] },
      gemini,
    ],
    "medium",
  );
  await press("ArrowDown");
  await press("ArrowDown");
  expect(row("Sonnet").hasAttribute("data-hl")).toBe(true);
  expect(calls.picks).toEqual([]);
  // Medium is Opus's (the running model's session levels), not Sonnet's: not listed for it.
  expect(levels().map((level) => level.name)).toEqual(["Low", "High", "Extra High", "Ultracode"]);
  expect(offLevels()).toEqual([]);
  const ultracode = [...tune().querySelectorAll<HTMLElement>("[role=radio]")].find(
    (node) => node.textContent === "Ultracode",
  )!;
  await click(ultracode);
  expect(calls.picks.at(-1)).toMatchObject({ id: "claude-Sonnet", effort: "ultracode" });
  // A harness that does not offer it lists none, Extra High or not.
  await click(tab("Codex"));
  await press("ArrowDown");
  await press("ArrowDown");
  expect(row("Nova").hasAttribute("data-hl")).toBe(true);
  expect(levels().map((level) => level.name)).not.toContain("Ultracode");
});

test("another model, then a level, then Fast each land at once, the level kept with Fast", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  await click(row("Sol"));
  const high = [...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!;
  await click(high);
  await click(fastSwitch());
  expect(levels()).toEqual([
    { name: "Low", checked: false },
    { name: "High", checked: true },
  ]);
  expect(calls.picks.map((pick) => [pick.id, pick.effort, !!pick.fast])).toEqual([
    ["codex-Sol", "low", false],
    ["codex-Sol", "high", false],
    ["codex-Sol", "high", true],
  ]);
  // Return on the picked model lands nothing again; it is the keyboard's commit, so it closes the
  // menu (a click keeps it open, #50998; Return then only closes it).
  await press("Enter");
  expect(calls.picks).toHaveLength(3);
  expect(calls.open).toBe(false);
});

test("a tab without the running model shows its first model's catalog levels", async () => {
  await openMenu();
  await click(tab("Codex"));
  expect(row("Sol").hasAttribute("data-hl")).toBe(true);
  expect(levels().map((level) => level.name)).toEqual(["Low", "High"]);
  expect(offLevels()).toEqual([]);
});

test("a level on the running model goes through the session's effort", async () => {
  const calls = await openMenu();
  await click([...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!);
  expect(calls.efforts).toEqual(["high"]);
  expect(calls.picks).toHaveLength(0);
});

test("Fast flips at once on the running model, before the session reports it", async () => {
  const calls = await openMenu();
  expect(fastSwitch().getAttribute("aria-checked")).toBe("false");
  await click(fastSwitch());
  expect(calls.fast).toEqual([true]);
  expect(fastSwitch().getAttribute("aria-checked")).toBe("true");
  expect(fastSwitch().querySelector("[data-on]")).not.toBeNull();
});

test("five Fast cycles on a running model missing from a nonempty catalog never pick another model", async () => {
  const calls = await openMenu([{ ...claude, models: [model("claude", "Sonnet")] }, codex]);
  for (let cycle = 0; cycle < 5; cycle++) {
    await click(fastSwitch());
    await click(fastSwitch());
  }
  expect(calls.fast).toEqual(Array.from({ length: 10 }, (_, i) => i % 2 === 0));
  expect(calls.picks).toHaveLength(0);
});

test("Fast on another model holds it with Fast and no level the person did not pick", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  await click(fastSwitch());
  expect(fastSwitch().getAttribute("aria-checked")).toBe("true");
  await click(chip());
  expect(calls.picks).toHaveLength(1);
  expect(calls.picks[0]).toMatchObject({ id: "codex-Sol", fast: true });
  expect(calls.picks[0]!.effort).toBeUndefined();
});

test("the chat's tab with no row for the running model still shows the session's levels", async () => {
  await openMenu([{ ...claude, models: [], more: [] }, codex]);
  expect(levels()).toEqual([
    { name: "Low", checked: false },
    { name: "Medium", checked: true },
    { name: "High", checked: false },
  ]);
  expect(fastSwitch()).not.toBeNull();
});

// Leo 2026-11-20 (ask-e8a6bcbb62): "when i tried toggling on fast ... it turned it to terra for some
// reason!!!! model picked got [messed] up". His Codex chat ran a model its tab did not list, so the
// tab's first model (GPT-6.1 Terra) stood in for it and Fast landed that model.
test("the chat's tab listing other models but not the running one toggles the session's Fast", async () => {
  const calls = await openMenu([
    { ...claude, models: [model("claude", "Sonnet", { canFast: true })], more: [] },
    codex,
  ]);
  expect(row("Sonnet").hasAttribute("data-hl")).toBe(false);
  expect(row("Sonnet").getAttribute("aria-selected")).not.toBe("true");
  expect(levels().find((level) => level.checked)?.name).toBe("Medium");
  await click(fastSwitch());
  expect(calls.fast).toEqual([true]);
  await click([...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "High")!);
  expect(calls.efforts).toEqual(["high"]);
  await press("Enter");
  expect(calls.picks).toHaveLength(0);
});

test("the inline accounts view lists active and other accounts, and Add account opens inline inside the model picker", async () => {
  const calls = await openMenu();
  await click(profileFooter()!);
  const panel = accountsPanel()!;
  expect(panel).not.toBeNull();
  expect(panel.querySelector("[data-current] .acpmux-cols-name")?.textContent).toBe("Max");
  const names = [...panel.querySelectorAll(".acpmux-cols-accounts-body [role=button] .acpmux-cols-name")].map(
    (node) => node.textContent,
  );
  expect(names).toEqual(["Max", "CLI login", "Work key"]);
  const add = panel.querySelector<HTMLElement>(".acpmux-cols-add")!;
  expect(add.querySelector(".acpmux-cols-name")?.textContent).toBe("Add another Claude account");
  expect(add.querySelector(".acpmux-cols-add-hint")?.textContent).toBe("Browser, CLI, or API key");
  const opened = watchLinks();
  await click(add);
  // Add account renders inline inside the model picker with no modal dialog and no jump to Settings.
  const inlineAdd = popup().querySelector<HTMLElement>('[data-testid="add-account-inline"]');
  expect(inlineAdd).not.toBeNull();
  expect(opened).toEqual([]);
  expect(document.querySelector('[role="dialog"].acpmux-add-account')).toBeNull();
  expect(calls.open).toBe(true);
  // Submitting adds the account and returns to the inline accounts view.
  await click(inlineAdd!.querySelector<HTMLButtonElement>('button[type="submit"]')!);
  expect(calls.added).toHaveLength(1);
  expect(popup().querySelector('[data-testid="add-account-inline"]')).toBeNull();
  expect(accountsPanel()).not.toBeNull();
  expect(calls.open).toBe(true);
});

test("Antigravity keeps multiple signed-in Google accounts selectable in the picker", async () => {
  const antigravity: QuickFamily = {
    id: "antigravity",
    name: "Antigravity",
    accountFamily: "antigravity",
    models: [model("antigravity", "Hydrogen", { efforts: [] })],
    more: [],
  };
  const calls = await openMenu([antigravity, claude], "medium", undefined, {
    family: "antigravity",
    current: "antigravity-Hydrogen",
    accounts: {
      family: "antigravity",
      builtins: { antigravity: { signedIn: true, email: "home@example.com" } },
      accounts: [
        {
          id: "antigravity-work",
          name: "work@example.com",
          email: "work@example.com",
          kind: "direct-subscription",
          signedIn: true,
        },
      ],
    },
  });

  await openCard();
  const panel = accountsPanel()!;
  const rows = [...panel.querySelectorAll<HTMLElement>(".acpmux-cols-acct-row")];
  expect(rows.some((row) => row.textContent?.includes("home@example.com"))).toBe(true);
  await click(rows.find((row) => row.textContent?.includes("work@example.com"))!);
  await settle();
  expect(calls.routes).toEqual(["antigravity-work"]);
  expect(calls.defaults).toEqual(["antigravity:antigravity-work"]);
  expect(accountsPanel()).toBeNull();
});

test("an account switch returns to the models view and keeps the menu open (#50998)", async () => {
  const calls = await openMenu();
  await click(profileFooter()!);
  const panel = accountsPanel()!;
  const work = [...panel.querySelectorAll<HTMLElement>("[role=button]")].find((node) =>
    node.textContent?.includes("Work key"),
  )!;
  await click(work);
  expect(calls.open).toBe(true);
  expect(accountsPanel()).toBeNull();
  expect(popup().querySelector(".acpmux-cols-body")).not.toBeNull();
});

// cmux#74125: an account picked in a chat is the one that harness's next chat starts on (a New Tab, a
// switch back from another harness, a relaunch): acpmux's family binding follows the chat's switch.
test("an account picked in a chat becomes its harness's default for new chats (cmux#74125)", async () => {
  const calls = await openMenu();
  await click(profileFooter()!);
  const work = [...accountsPanel()!.querySelectorAll<HTMLElement>("[role=button]")].find((node) =>
    node.textContent?.includes("Work key"),
  )!;
  await click(work);
  await settle();
  expect(calls.routes).toEqual(["key"]);
  expect(calls.defaults).toEqual(["claude:key"]);
});

test("accounts live inline inside the model picker with a compact footer trigger and zero modal or floating card", async () => {
  await openMenu();
  const frame = popup().querySelector<HTMLElement>(".acpmux-cols-frame")!;
  expect(frame.dataset.panel).toBe("models");
  expect(accountsPanel()).toBeNull();
  expect(document.querySelector(".acpmux-cols-card")).toBeNull();
  // The footer reads the same at any account count: the account with a chevron, then + Add account.
  const foot = profileFooter()!;
  expect(foot.querySelector(".acpmux-cols-profile-harness")?.textContent).toBe("Claude");
  expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("Max");
  expect(foot.querySelector(".acpmux-cols-profile-count")).toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-chev")).not.toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-meta")).toBeNull();
  expect(popup().querySelector(".acpmux-cols-profile-add")).not.toBeNull();
  await click(foot);
  expect(frame.dataset.panel).toBe("accounts");
  expect(popup().contains(accountsPanel()!)).toBe(true);
  expect(document.querySelector(".acpmux-cols-card")).toBeNull();
  expect(document.querySelector('[role="dialog"].acpmux-add-account')).toBeNull();
  await goBack();
  expect(frame.dataset.panel).toBe("models");
  expect(popup().querySelector(".acpmux-cols-body")).not.toBeNull();
});

test("single-account footer splits active account from a direct + Add account button that returns to Models", async () => {
  await openMenu(undefined, "medium", undefined, { accounts: { accounts: [], family: "claude" } });
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  const trigger = profileFooter()!;
  expect(trigger.querySelector(".acpmux-cols-profile-harness")?.textContent).toBe("Claude");
  expect(trigger.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("CLI login");
  expect(trigger.querySelector(".acpmux-cols-profile-chev")).not.toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-divider")).not.toBeNull();
  const directAdd = foot.querySelector<HTMLButtonElement>(".acpmux-cols-profile-add")!;
  expect(directAdd).not.toBeNull();
  expect(directAdd.textContent).toContain("Add account");
  await click(directAdd);
  const inlineAdd = popup().querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  expect(inlineAdd).not.toBeNull();
  expect(inlineAdd.querySelector(".acpmux-add-account-back")?.textContent).toContain("Models");
  expect(inlineAdd.querySelector(".acpmux-add-account-subtitle")?.textContent).toBe("Add Claude account");
  await click(inlineAdd.querySelector<HTMLButtonElement>(".acpmux-add-account-back")!);
  expect(popup().querySelector('[data-testid="add-account-inline"]')).toBeNull();
  expect(popup().querySelector(".acpmux-cols-body")).not.toBeNull();
});

test("Escape steps back from inline accounts to models before closing the menu", async () => {
  const calls = await openMenu();
  await click(profileFooter()!);
  expect(accountsPanel()).not.toBeNull();
  await act(async () => {
    accountsPanel()!.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
  expect(accountsPanel()).toBeNull();
  expect(calls.open).toBe(true);
});

test("the inline accounts view has no floating card rules left in quickModelColumns.css", async () => {
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("./quickModelColumns.css", import.meta.url), "utf8");
  expect(css).toContain(".acpmux-cols-accounts");
  expect(css).toContain(".acpmux-cols-subhead");
  expect(css).not.toMatch(/\.acpmux-cols-card\.ui-popup/);
});

// cmux#63167: a chat on Claude Code (sr2 internal) showed "CLI login · Claude Code". With no route
// bound, the inline panel names the sign-in acpmux reports for the chat, and the harness by its own name.
const claudeCode: QuickFamily = { ...claude, name: "Claude Code" };
const sr2: QuickFamily = {
  id: "claude-sr2",
  name: "Claude Code (sr2 internal)",
  mark: "claude",
  accountFamily: "claude-sr2",
  models: [model("claude-sr2", "Opus", { efforts: ["low", "medium", "high"] }), model("claude-sr2", "Haiku")],
  more: [],
};
const noRoutes: ChatAccountList = { accounts: [], family: "claude-sr2" };
const cardWho = () => {
  const panel = accountsPanel()!;
  return {
    name: panel.querySelector("[data-current] .acpmux-cols-name")?.textContent,
    detail: panel.querySelector(".acpmux-cols-subhead-title")?.textContent,
    rows: [
      ...panel.querySelectorAll(".acpmux-cols-accounts-body [role=button]:not([data-current]) .acpmux-cols-name"),
    ].map((node) => node.textContent),
  };
};
const openCard = () => click(profileFooter()!);
const onSr2 = { family: "claude-sr2", current: "claude-sr2-Opus", signIn: "SR2 account pool (sr2 claude)" };

test("a chat on SR2 names its harness, not CLI login nor the launcher's pool, and the tab under it (#63167, #66547)", async () => {
  await openMenu([claudeCode, sr2, codex], "medium", undefined, { ...onSr2, accounts: noRoutes });
  const footer = profileFooter()!;
  expect(footer.getAttribute("aria-label")).not.toContain("CLI login");
  await openCard();
  const who = cardWho();
  expect(who.name).toBe("Claude Code (sr2 internal)");
  expect(who.detail).toBe("Claude Code");
  expect(who.rows).not.toContain("CLI login");
});

// A chat on sr2 listed Claude Code (another harness) under "Other Claude Code accounts", and its
// Add account added to sr2: no way to tell a harness from an account, nor where an account lands.
// The inline panel keeps a Harness section (sr2 checked) and that harness's accounts with its own Add.
test("the inline accounts view keeps harnesses apart from accounts; a harness pick moves the check and the Add", async () => {
  await openMenu([claudeCode, sr2, codex], "medium", undefined, { ...onSr2, accounts: noRoutes });
  await openCard();
  const panel = accountsPanel()!;
  const captions = () => [...panel.querySelectorAll(".acpmux-cols-caption")].map((node) => node.textContent);
  const harnessRows = () =>
    [...panel.querySelectorAll<HTMLElement>('[role="group"][aria-label="Harness"] [role=button]')].map((node) => ({
      name: node.querySelector(".acpmux-cols-name")?.textContent,
      current: node.getAttribute("aria-current") === "true",
    }));
  const addRow = () => panel.querySelector(".acpmux-cols-add .acpmux-cols-name")?.textContent;
  expect(captions()).toEqual(["Harness", "Accounts on Claude Code (sr2 internal)"]);
  expect(harnessRows()).toEqual([
    { name: "Claude Code", current: false },
    { name: "Claude Code (sr2 internal)", current: true },
  ]);
  expect(addRow()).toBe("Add account to Claude Code (sr2 internal)…");
  await click([...panel.querySelectorAll<HTMLElement>('[role="group"][aria-label="Harness"] [role=button]')][0]!);
  expect(accountsPanel()).not.toBeNull();
  expect(harnessRows()).toEqual([
    { name: "Claude Code", current: true },
    { name: "Claude Code (sr2 internal)", current: false },
  ]);
  expect(addRow()).toBe("Add account to Claude Code…");
  const opened = watchLinks();
  await click(panel.querySelector<HTMLElement>(".acpmux-cols-add")!);
  // Add account opens inline inside the picker with no modal and no jump to Settings.
  expect(popup().querySelector('[data-testid="add-account-inline"]')).not.toBeNull();
  expect(opened).toEqual([]);
  expect(document.querySelector('[role="dialog"].acpmux-add-account')).toBeNull();
});

// cmux#66547: a chat Chief started with `cmux agents chat new --harness claude-sr2` read "SR2 token"
// (a Cloud-only account to the person) while their own new chat on the same harness read "Claude
// Code (sr2 internal)". Both run the same launcher: whatever a launcher harness reports, the card
// names the account exactly as the composer does before any sign-in is reported.
// The first case is the composer's default: a new chat on the harness, nothing reported yet.
const sr2Default = { name: "Claude Code (sr2 internal)", detail: "Claude Code" };
for (const signIn of [
  undefined,
  "SR2 token (sr2 claude)",
  "SR2 account pool (sr2 claude)",
  "Subrouter account pool (sr claude proxy)",
]) {
  test(`a chat on a launcher harness reporting ${signIn ?? "nothing"} shows the composer's default account (#66547)`, async () => {
    await openMenu([claudeCode, sr2, codex], "medium", undefined, {
      family: "claude-sr2",
      current: "claude-sr2-Opus",
      accounts: noRoutes,
      ...(signIn ? { signIn } : {}),
    });
    await openCard();
    const who = cardWho();
    expect({ name: who.name, detail: who.detail }).toEqual(sr2Default);
    expect(`${who.name} ${who.detail} ${who.rows.join(" ")}`).not.toMatch(/token|pool/i);
  });
}

test("a Claude Code chat with no route bound names its reported subscription (#63167)", async () => {
  await openMenu([claudeCode, codex], "medium", undefined, {
    accounts: { accounts: [], family: "claude" },
    signIn: "Claude subscription (keychain)",
  });
  await openCard();
  expect(cardWho().name).toBe("Claude subscription");
  expect(cardWho().detail).toBe("Claude Code");
});

test("a Codex chat, whose sign-in acpmux does not report, keeps its own CLI login (#63167)", async () => {
  await openMenu([claude, codex], "medium", undefined, {
    family: "codex",
    current: "codex-Sol",
    accounts: { accounts: [], family: "codex" },
  });
  await openCard();
  expect(cardWho().name).toBe("CLI login");
  expect(cardWho().detail).toBe("Codex");
});

test("the chat's sign-in never shows on another harness's tab (#63167)", async () => {
  await openMenu([claudeCode, sr2, codex], "medium", undefined, { ...onSr2, accounts: noRoutes });
  await click(tab("Codex"));
  await openCard();
  expect(cardWho().name).not.toContain("SR2");
  expect(cardWho().detail).toBe("Codex");
});

test("on a chat, another harness's accounts list every account of that harness, and a pick sets its default", async () => {
  const calls = await openMenu([claude, codex], "medium", undefined, {
    family: "claude",
    listFamily: (family) => ({
      family,
      active: "codex-5",
      scope: "family",
      builtins: { codex: { email: "work@cmux.dev", signedIn: true, enabled: false } },
      accounts: [
        { id: "codex-3", name: "ChatGPT", kind: "direct-subscription", email: "work@cmux.dev", signedIn: true },
        { id: "codex-5", name: "ChatGPT 2", kind: "direct-subscription", email: "home@cmux.dev", signedIn: true },
      ],
    }),
  });
  await click(tab("Codex"));
  await openCard();
  expect(calls.listFamilyCalls).toEqual(["codex"]);
  const rows = () =>
    [...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-acct-row")].map(
      (row) => `${row.querySelector(".acpmux-cols-name")?.textContent}${row.hasAttribute("data-current") ? " *" : ""}`,
    );
  expect(rows()).toEqual(["home@cmux.dev *", "work@cmux.dev"]);
  await click(
    [...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-acct-row")].find((row) =>
      row.textContent?.includes("work@cmux.dev"),
    )!,
  );
  expect(calls.defaults).toEqual(["codex:codex-3"]);
  expect(calls.routes).toEqual([]);
});

test("on a chat, another harness's accounts show only the loading row until its list arrives", async () => {
  let arrive: (list: ChatAccountList) => void = () => {};
  await openMenu([claude, codex], "medium", undefined, {
    family: "claude",
    listFamily: () => new Promise<ChatAccountList>((resolve) => (arrive = resolve)),
  });
  await click(tab("Codex"));
  await openCard();
  expect(accountsPanel()!.querySelector("[data-current]")).toBeNull();
  expect(accountsPanel()!.querySelectorAll(".acpmux-cols-acct-row")).toHaveLength(0);
  expect(accountsPanel()!.querySelector(".acpmux-cols-note")?.textContent).toBe("…");
  await act(async () =>
    arrive({
      family: "codex",
      active: "codex-5",
      scope: "family",
      accounts: [{ id: "codex-5", name: "ChatGPT", kind: "direct-subscription", email: "home@cmux.dev" }],
    }),
  );
  expect(accountsPanel()!.querySelector("[data-current] .acpmux-cols-name")?.textContent).toBe("home@cmux.dev");
});

test("a bound route still names the account; the default row stays the harness login (#63167)", async () => {
  await openMenu(undefined, "medium", undefined, { signIn: "API key (ANTHROPIC_API_KEY, from route Max)" });
  await openCard();
  expect(cardWho().name).toBe("Max");
  expect(cardWho().rows[0]).toBe("CLI login");
});

test("back to the default in this opening, the old route's reported sign-in is not shown as the login (#63167)", async () => {
  await openMenu(undefined, "medium", undefined, { signIn: "API key (ANTHROPIC_API_KEY, from route Max)" });
  await openCard();
  await click(
    [...accountsPanel()!.querySelectorAll<HTMLElement>("[role=button]")].find(
      (node) => node.querySelector(".acpmux-cols-name")?.textContent === "CLI login",
    )!,
  );
  await openCard();
  expect(cardWho().name).toBe("CLI login");
});

for (const [why, signIn] of [
  ["no sign-in reported", undefined],
  ["acpmux found none it could read", "No sign-in found"],
] as const) {
  test(`with ${why} the card keeps the harness login (#63167)`, async () => {
    await openMenu([claudeCode, codex], "medium", undefined, { accounts: noRoutes, ...(signIn ? { signIn } : {}) });
    await openCard();
    expect(cardWho().name).toBe("CLI login");
    expect(cardWho().detail).toBe("Claude Code");
  });
}

test("the footer never names the account twice: Claude Code over Claude Code (#66053)", async () => {
  await openMenu([claudeCode, sr2, codex], "medium", undefined, { accounts: { accounts: [], family: "claude" } });
  expect(profileFooter()!.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("Claude Code");
  expect(profileFooter()!.querySelector(".acpmux-cols-profile-meta")).toBeNull();
  await openCard();
  const who = cardWho();
  expect(who.name).toBe("Claude Code");
  expect(who.rows).toContain("Claude Code (sr2 internal)");
});

test("a harness this Mac does not have draws a non-interactive placeholder in the footer", async () => {
  await openMenu();
  await click(tab("Antigravity"));
  const foot = popup().querySelector(".acpmux-cols-profile-foot")!;
  expect(foot.querySelector("button.acpmux-cols-profile-bar")).toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-bar[data-placeholder]")).not.toBeNull();
  // Back on the chat's harness, the account switcher is there (Leo 2026-10-29: it stays).
  await click(tab("Claude"));
  expect(popup().querySelector("button.acpmux-cols-profile-bar")).not.toBeNull();
});

test("Escape clears a search before it closes the menu", async () => {
  const calls = await openMenu();
  const input = popup().querySelector<HTMLInputElement>(".acpmux-cols-search input")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, "sol");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await settle();
  expect(rows().map((node) => node.querySelector(".acpmux-cols-name")?.textContent)).toEqual(["Sol"]);
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
  expect(input.value).toBe("");
  expect(calls.open).toBe(true);
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
  expect(calls.open).toBe(false);
});

test("a level picked by hand under a search does not outlast the menu: the same search reopened shows its own level", async () => {
  const calls = await openMenu();
  const search = async (text: string) => {
    const input = popup().querySelector<HTMLInputElement>(".acpmux-cols-search input")!;
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
      setter.call(input, text);
      input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
    });
    await settle();
  };
  const checked = () => levels().find((level) => level.checked)?.name;
  await search("sol high");
  expect(checked()).toBe("High");
  const low = [...tune().querySelectorAll<HTMLElement>("[role=radio]")].find((node) => node.textContent === "Low")!;
  await click(low);
  expect(checked()).toBe("Low");
  // Escape clears the search, then closes the menu; the chip opens it again.
  await press("Escape");
  await press("Escape");
  expect(calls.open).toBe(false);
  await act(async () => document.querySelector<HTMLButtonElement>("button[data-menu='model']")!.click());
  await settle();
  await search("sol high");
  expect(checked()).toBe("High");
});

test("a re-render never takes the keyboard back from a control outside the menu", async () => {
  const calls = await openMenu();
  const input = popup().querySelector<HTMLInputElement>(".acpmux-cols-search input")!;
  expect(document.activeElement).toBe(input);
  // Another chip's menu took the keyboard while this one is still open.
  const other = document.createElement("button");
  document.body.append(other);
  other.focus();
  await act(async () => root!.render(<Harness calls={calls} list={[claude, codex, gemini]} startEffort="medium" />));
  await settle();
  expect(document.activeElement).toBe(other);
  other.remove();
});

// Sign-in / readiness issues live only inside the inline accounts view, never as a banner across the main
// model picker menu, and stay scoped to the harness they apply to.
const authRow = () => accountsPanel()?.querySelector<HTMLElement>(".acpmux-cols-auth") ?? null;
const authActions = () => [...(authRow()?.querySelectorAll("button") ?? [])].map((button) => button.textContent);
async function search(text: string) {
  const input = popup().querySelector<HTMLInputElement>(".acpmux-cols-search input")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, text);
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await settle();
}
const local = { host: null, login: { kind: "terminal" as const, command: "claude /login", host: null } };
const SIGN_IN_CLAUDE = translate("auth.fix.signInTo", { name: "Claude Code" });
const CHECK_AGAIN = translate("harnesses.checkAgain");
const cases: { name: string; auth: SessionAuth; words: string; actions: string[] }[] = [
  {
    name: "an expired local login",
    auth: { state: "expired", source: "authCheck", evidenceAt: 1, harness: "Claude Code", ...local },
    words: translate("auth.login.expired", { agent: "Claude Code" }),
    actions: [SIGN_IN_CLAUDE, CHECK_AGAIN],
  },
  {
    name: "a turn that found it signed out",
    auth: { state: "signedOut", source: "turn", evidenceAt: 1, harness: "Claude Code", ...local },
    words: translate("auth.login.signedOut", { agent: "Claude Code" }),
    actions: [SIGN_IN_CLAUDE, CHECK_AGAIN],
  },
  {
    // The strongest false-ready case: a route login is no local terminal login.
    name: "a route that needs sign-in",
    auth: {
      state: "routeAuthNeeded",
      source: "routeProbe",
      evidenceAt: 1,
      host: null,
      login: { kind: "route", routeId: "team-route" },
    },
    words: "team-route",
    actions: [CHECK_AGAIN],
  },
  {
    name: "a signed-out harness on another machine",
    auth: {
      state: "signedOut",
      source: "peerLink",
      evidenceAt: 1,
      harness: "Claude Code",
      host: "studio-mac",
      login: { kind: "terminal", command: "claude /login", host: "studio-mac" },
    },
    words: "On studio-mac, run claude /login.",
    actions: [CHECK_AGAIN],
  },
  {
    name: "an unreachable machine",
    auth: { state: "peerUnreachable", source: "peerLink", evidenceAt: 1, harness: "Claude Code", host: "studio-mac" },
    words: "studio-mac",
    actions: [CHECK_AGAIN],
  },
];
for (const { name, auth, words, actions } of cases)
  test(`${name}: the readiness row lives only inside the account card and offers its actions`, async () => {
    const calls = await openMenu(undefined, undefined, auth);
    // Never rendered as a banner inside the main model picker columns.
    expect(popup().querySelector(".acpmux-cols-strips .acpmux-cols-auth")).toBeNull();
    await openCard();
    expect(authRow()?.textContent, name).toContain(words);
    expect(authRow()?.querySelector("span")?.textContent).toBe(authText(auth));
    expect(authActions()).toEqual(actions);
    // Switching to another harness tab does not show this chat's auth issue on its inline accounts panel.
    await goBack();
    await click(tab("Codex"));
    expect(popup().querySelector(".acpmux-cols-strips .acpmux-cols-auth")).toBeNull();
    await openCard();
    expect(authRow()).toBeNull();
    await goBack();
    await click(tab("Claude"));
    await openCard();
    const check = [...authRow()!.querySelectorAll("button")].find((button) => button.textContent === CHECK_AGAIN)!;
    await click(check);
    expect(calls.refreshes).toBe(1);
    expect(calls.open).toBe(true);
    const signIn = [...authRow()!.querySelectorAll("button")].find((button) => button.textContent === SIGN_IN_CLAUDE);
    if (signIn) {
      await click(signIn);
      expect(calls.logins).toBe(1);
      expect(calls.open).toBe(false);
    }
  });

test("an unknown verdict draws no readiness row, before or during a search", async () => {
  await openMenu(undefined, undefined, { state: "unknown", source: "none", evidenceAt: null });
  expect(popup().querySelector(".acpmux-cols-auth")).toBeNull();
  await openCard();
  expect(authRow()).toBeNull();
  await goBack();
  await search("sol");
  expect(popup().querySelector(".acpmux-cols-auth")).toBeNull();
});

test("an expired default claude auth verdict does not bleed onto claude-sr2", async () => {
  const claudeSignedOut: QuickFamily = {
    ...claudeCode,
    note: "Signed out",
    logIn: () => undefined,
    logInLabel: SIGN_IN_CLAUDE,
    launch: true,
    models: [],
    more: [],
  };
  await openMenu(
    [sr2, claudeSignedOut, codex],
    "medium",
    { state: "expired", source: "authCheck", evidenceAt: 1, harness: "claude", ...local },
    { ...onSr2, accounts: noRoutes },
  );
  // No banner in the main picker menu.
  expect(popup().querySelector(".acpmux-cols-strips .acpmux-cols-auth")).toBeNull();
  await openCard();
  // sr2 itself does not show claude's expired sign-in banner.
  expect(authRow()).toBeNull();
  // Default Claude Code stays visible in the Harness section with its Signed out detail.
  const harnessRows = [
    ...accountsPanel()!.querySelectorAll<HTMLElement>('[role="group"][aria-label="Harness"] [role=button]'),
  ].map((node) => ({
    name: node.querySelector(".acpmux-cols-name")?.textContent,
    detail: node.querySelector(".acpmux-cols-detail")?.textContent,
  }));
  expect(harnessRows).toEqual([
    { name: "Claude Code (sr2 internal)", detail: undefined },
    { name: "Claude Code", detail: "Signed out" },
  ]);
  // Clicking the signed-out Claude Code harness switches the inline view to offer its sign-in CTA.
  await click(
    [...accountsPanel()!.querySelectorAll<HTMLElement>('[role="group"][aria-label="Harness"] [role=button]')][1]!,
  );
  expect(accountsPanel()!.querySelector(".acpmux-cols-signin")?.textContent).toBe(SIGN_IN_CLAUDE);
});

for (const refuseLaunch of [true, false])
  test(`a launch-only harness picked in the card ${refuseLaunch ? "stays open when refused" : "closes the menu once launched"}`, async () => {
    const launcher: QuickFamily = { ...claudeCode, launch: true, models: [], more: [] };
    const calls = await openMenu([sr2, launcher, codex], "medium", undefined, {
      ...onSr2,
      accounts: noRoutes,
      refuseLaunch,
    });
    await openCard();
    await click(
      [...accountsPanel()!.querySelectorAll<HTMLElement>('[role="group"][aria-label="Harness"] [role=button]')][1]!,
    );
    expect(calls.launches).toEqual(["claude"]);
    expect(!!document.querySelector(".acpmux-cols")).toBe(refuseLaunch);
  });

test("when an auth note has no terminal/cmux login action, the inline accounts view keeps the owner's own sign-in CTA", async () => {
  let ownerLogins = 0;
  const claudeSignedOut: QuickFamily = {
    ...claudeCode,
    note: "Signed out",
    logIn: () => {
      ownerLogins += 1;
    },
    logInLabel: SIGN_IN_CLAUDE,
    models: [],
    more: [],
  };
  await openMenu(
    [claudeSignedOut, codex],
    "medium",
    {
      state: "routeAuthNeeded",
      source: "routeProbe",
      evidenceAt: 1,
      harness: "claude",
      host: null,
      login: { kind: "route", routeId: "team-route" },
    },
    { family: "claude", accounts: { accounts: [], family: "claude" } },
  );
  await openCard();
  expect(authRow()?.textContent).toContain("team-route");
  const cta = accountsPanel()!.querySelector<HTMLElement>(".acpmux-cols-signin");
  expect(cta?.textContent).toBe(SIGN_IN_CLAUDE);
  await click(cta!);
  expect(ownerLogins).toBe(1);
});

test("a harness this Mac does not have keeps its Install row with no auth banner in the main menu", async () => {
  await openMenu(undefined, undefined, cases[0]!.auth);
  await click(tab("Antigravity"));
  expect(popup().querySelector(".acpmux-cols-strips .acpmux-cols-auth")).toBeNull();
  expect(
    [...popup().querySelectorAll("[role=listbox] [role=button]")].some(
      (row) => row.textContent === translate("harnesses.install"),
    ),
  ).toBe(true);
});

test("a harness this Mac does not have leads its list with its note and Install row, above its models", async () => {
  await openMenu();
  await click(tab("Antigravity"));
  const rows = [...popup().querySelectorAll("[role=listbox][aria-label] > .acpmux-cols-row")]
    .filter((row) => row.closest("[role=listbox]")?.getAttribute("aria-label") === translate("picker.model"))
    .map((row) => row.textContent?.trim());
  expect(rows.slice(0, 3)).toEqual(["Antigravity not installed", translate("harnesses.install"), "Pro"]);
});

// Add account on a one-login harness stays inline inside the model picker (no modal, no Settings jump).
test("Add account on a one-login harness renders inline in the picker and runs terminal login on submit", async () => {
  const antigravity: QuickFamily = {
    id: "agy",
    name: "Antigravity",
    accountFamily: "antigravity",
    models: [model("agy", "Hydrogen", { efforts: [] })],
    more: [],
  };
  const calls = await openMenu([antigravity, claude], "medium", undefined, {
    family: "claude",
    current: "agy-Hydrogen",
    terminalLogIn: true,
  });
  await click(tab("Antigravity"));
  await click(profileFooter()!);
  const add = accountsPanel()!.querySelector<HTMLElement>(".acpmux-cols-add")!;
  const opened = watchLinks();
  await click(add);
  const inlineAdd = popup().querySelector<HTMLElement>('[data-testid="add-account-inline"]');
  expect(inlineAdd).not.toBeNull();
  expect(opened).toEqual([]);
  expect(document.querySelector('[role="dialog"].acpmux-add-account')).toBeNull();
  await click(inlineAdd!.querySelector<HTMLButtonElement>('button[type="submit"]')!);
  expect(calls.terminalLogins).toEqual(["antigravity"]);
  expect(calls.added).toEqual([]);
});

test("inline accounts view hides uninstalled sibling routes like Gemini CLI", async () => {
  const antigravity: QuickFamily = {
    id: "agy",
    name: "Antigravity",
    group: "gemini",
    accountFamily: "antigravity",
    models: [model("agy", "Hydrogen", { efforts: [] })],
    more: [],
  };
  const geminiMissing: QuickFamily = {
    id: "gemini",
    name: "Gemini CLI",
    group: "gemini",
    accountFamily: "gemini",
    note: "Not installed",
    notInstalled: true,
    setUp: () => undefined,
    models: [],
    more: [],
  };
  await openMenu([antigravity, geminiMissing, claude], "medium", undefined, {
    family: "claude",
    current: "agy-Hydrogen",
    terminalLogIn: true,
  });
  await click(tab("Antigravity"));
  await click(profileFooter()!);
  expect(accountsPanel()!.textContent).not.toContain("Gemini CLI");
  expect(accountsPanel()!.textContent).not.toContain("Not installed");
});

test("inline accounts view hides unavailable and legacy Gemini CLI routes beside Antigravity while keeping logged-in profiles", async () => {
  const antigravity: QuickFamily = {
    id: "antigravity",
    name: "Antigravity",
    mark: "gemini",
    accountFamily: "antigravity",
    models: [model("antigravity", "Gemini 4 Neon", { efforts: ["medium"] })],
    more: [],
  };
  const geminiUnavailable: QuickFamily = {
    id: "gemini",
    name: "Antigravity",
    mark: "gemini",
    accountFamily: "gemini",
    unavailable: true,
    note: "Unavailable",
    models: [],
    more: [],
  };
  await openMenu([geminiUnavailable, antigravity, claude], "medium", undefined, {
    family: "antigravity",
    current: "antigravity-Gemini 4 Neon",
    accounts: {
      accounts: [{ id: "work", name: "Work", kind: "direct-subscription" }],
      family: "antigravity",
    },
  });
  await openCard();
  const who = cardWho();
  expect(who.name).toBe("CLI login");
  expect(who.detail).toBe("Antigravity");
  expect(who.rows).toContain("Work");
  expect(who.rows).not.toContain("Antigravity");
  expect(accountsPanel()!.textContent).not.toContain("Unavailable");
});

test("account card hides working legacy Gemini CLI route when Antigravity is available", async () => {
  const antigravity: QuickFamily = {
    id: "antigravity",
    name: "Antigravity",
    mark: "gemini",
    accountFamily: "antigravity",
    models: [model("antigravity", "Gemini 4 Neon", { efforts: ["medium"] })],
    more: [],
  };
  const geminiWorking: QuickFamily = {
    id: "gemini",
    name: "Antigravity",
    mark: "gemini",
    accountFamily: "gemini",
    models: [model("gemini", "Gemini 4 Neon", { efforts: ["medium"] })],
    more: [],
  };
  await openMenu([antigravity, geminiWorking, claude], "medium", undefined, {
    family: "antigravity",
    current: "antigravity-Gemini 4 Neon",
    accounts: { accounts: [], family: "antigravity" },
  });
  await openCard();
  const who = cardWho();
  expect(who.name).toBe("CLI login");
  expect(who.detail).toBe("Antigravity");
  expect(who.rows).not.toContain("Antigravity");
});

test("harness install/setup strip sits in the models column, not above the left rail", async () => {
  await openMenu(undefined, "medium", undefined, {
    setup: { text: "Installing Gemini CLI…", detail: "npm i -g @google/gemini-cli", busy: true, actions: [] },
  });
  const strips = popup().querySelector(".acpmux-cols-strips")!;
  const lists = popup().querySelector(".acpmux-cols-lists")!;
  expect(strips.querySelector(".acpmux-cols-setup")).toBeNull();
  const wrap = lists.querySelector(":scope > .acpmux-cols-setup-wrap");
  expect(wrap).not.toBeNull();
  expect(wrap?.querySelector(".acpmux-cols-setup")?.textContent).toContain("Installing Gemini CLI…");
});

// A trace of the real app (2026-12-06): a search for "o" matched 773 models, every match was drawn, and
// each key restyled, measured and animated all of them (p95 117 ms a key). Only the rows near the view
// draw now, and the keyboard still reaches, shows and lands a row far down the list.
test("a search matching hundreds of models draws a view's worth of rows; the keyboard still reaches and lands a far one", async () => {
  const many = (family: QuickFamily, name: string, count: number): QuickFamily => ({
    ...family,
    models: Array.from({ length: count }, (_, at) => model(family.id, `${name} ${String(at).padStart(3, "0")}`)),
    more: [],
  });
  // Rows and headings 28 px tall, stacked under a 4 px padding in a models column 300 px tall (each
  // empty block as tall as its style); jsdom lays nothing out.
  fakeLayout = (window) => {
    const proto = window.HTMLElement.prototype;
    const heightOf = (node: HTMLElement) =>
      node.matches(".acpmux-cols-row, .acpmux-cols-group") ? 28 : Number.parseFloat(node.style.height) || 0;
    Object.defineProperty(proto, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return heightOf(this);
      },
    });
    Object.defineProperty(proto, "offsetTop", {
      configurable: true,
      get(this: HTMLElement) {
        if (!this.parentElement?.matches("[role=listbox]")) return 0;
        let top = 4;
        for (let node = this.previousElementSibling; node; node = node.previousElementSibling)
          top += heightOf(node as HTMLElement);
        return top;
      },
    });
    Object.defineProperty(proto, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.matches("[role=listbox]") ? 300 : 0;
      },
    });
  };
  const calls = await openMenu([many(claude, "Opus", 250), many(codex, "Sol", 220), gemini]);
  await search("o");
  const matches = 250 + 220 + 1;
  const drawn = () => popup().querySelectorAll("[role=listbox] [role=option]").length;
  const animated = () => popup().querySelectorAll("[role=listbox] :is([data-entering], [data-flipping])").length;
  expect(drawn()).toBeGreaterThan(0);
  expect(drawn()).toBeLessThanOrEqual(60);
  expect(animated()).toBeLessThanOrEqual(60);
  // Each drawn row names its place in the whole list.
  expect(rows()[0]!.getAttribute("aria-setsize")).toBe(String(matches));

  const steps = 150;
  for (let step = 0; step < steps; step++) await press("ArrowDown");
  const input = popup().querySelector<HTMLInputElement>(".acpmux-cols-search input")!;
  const active = input.getAttribute("aria-activedescendant");
  expect(active).toBe(`acpmux-cols-model-${steps}`);
  const highlighted = document.getElementById(active!)!;
  expect(highlighted.getAttribute("role")).toBe("option");
  expect(highlighted.hasAttribute("data-hl")).toBe(true);
  expect(highlighted.getAttribute("aria-posinset")).toBe(String(steps + 1));
  // The column scrolled to it: its neighbours draw too, and still only a view's worth.
  const listbox = popup().querySelector<HTMLElement>("[role=listbox]")!;
  expect(listbox.scrollTop).toBeGreaterThan(0);
  expect(listbox.querySelector(`[aria-posinset="${steps}"]`)).not.toBeNull();
  expect(drawn()).toBeLessThanOrEqual(60);
  expect(animated()).toBeLessThanOrEqual(60);

  // A scroll back to the top draws the first rows again, under their heading, and keeps the highlight.
  await act(async () => {
    listbox.scrollTop = 0;
    listbox.dispatchEvent(new dom!.window.Event("scroll"));
  });
  await settle();
  expect(listbox.querySelector('[aria-posinset="1"]')).not.toBeNull();
  expect(listbox.querySelector(".acpmux-cols-group")?.textContent).toContain("Claude");
  expect(document.getElementById(active!)?.hasAttribute("data-hl")).toBe(true);
  expect(drawn()).toBeLessThanOrEqual(60);

  const name = highlighted.querySelector(".acpmux-cols-name")!.textContent;
  await press("Enter");
  expect(calls.picks.map((pick) => pick.name)).toEqual([name!]);
  expect(calls.open).toBe(false);
});

// The Cloud plan's included models (cloudV2Inference.ts): an entry of the provider's own whose rows carry a note.
// Austin 2026-12-06, on a narrow picker whose name wrapped one letter a line beside a note that never shrank and a
// rail tooltip that read "Particle · CLI login".
const particle: QuickFamily = {
  id: "particle",
  name: "Particle",
  mark: "provider:cmux",
  accountName: "Included with your plan",
  models: [
    { ...model("particle", "Particle-1"), tag: "Included · ZDR" },
    { ...model("particle", "DeepSeek V4.1 Flash"), tag: "Included · ZDR" },
  ],
  more: [],
};

test("a row with a note is marked for the one-line layout and its note names itself whole", async () => {
  await openMenu([particle, claude], "medium", undefined, { family: "particle", current: "particle-Particle-1" });
  const tagged = row("DeepSeek V4.1 Flash");
  expect(tagged.hasAttribute("data-tagged")).toBe(true);
  const note = tagged.querySelector<HTMLElement>(".acpmux-cols-tag")!;
  expect(note.textContent).toBe("Included · ZDR");
  // Cut by a narrow menu, the note's tooltip says it whole.
  expect(note.getAttribute("title")).toBe("Included · ZDR");
  // The name comes first, then the note, then the check: the check never sits inside the note.
  const order = [...tagged.children].map((child) => child.className.split(" ")[0]);
  expect(order.indexOf("acpmux-cols-name")).toBeLessThan(order.indexOf("acpmux-cols-tag"));
  expect(order.indexOf("acpmux-cols-tag")).toBeLessThan(order.indexOf("acpmux-cols-check"));
  // A plain row is untouched.
  await click(tab("Claude"));
  expect(row("Haiku").hasAttribute("data-tagged")).toBe(false);
});

test("an entry the plan includes names that in its profile footer, never CLI login", async () => {
  await openMenu([particle, claude], "medium", undefined, { family: "particle", current: "particle-Particle-1" });
  const footer = profileFooter()!;
  expect(footer.getAttribute("title")).toBe("Particle Included with your plan");
  expect(footer.getAttribute("aria-label")).not.toContain("CLI login");
});

test("menuSizeNames: included row notes never widen the menu; only short tags measure with the name", () => {
  const base: QuickFamily = {
    ...particle,
    models: [model("particle", "Particle-1 (Lil Cmux)"), model("particle", "DeepSeek V4.1 Flash")],
  };
  const withNotes: QuickFamily = {
    ...particle,
    models: [
      {
        ...model("particle", "Particle-1 (Lil Cmux)"),
        tag: "Included · Non-ZDR (1.5x)",
        tagTitle: "Included with your plan · shared-data mode · 1.5× more included usage",
      },
      { ...model("particle", "DeepSeek V4.1 Flash"), tag: "Included · ZDR" },
    ],
  };
  expect(menuSizeNames([withNotes, claude])).toEqual(menuSizeNames([base, claude]));
  const withBadge: QuickFamily = {
    ...claude,
    models: [{ ...model("claude", "Opus"), tag: "New" }],
  };
  expect(menuSizeNames([withBadge])).toContain("Opus  New");
});

test("roomAround: a flex-growing row note (.acpmux-cols-tag) never inflates measured menu chrome", () => {
  installDom();
  const makeRow = (withTag: boolean) => {
    const rowEl = document.createElement("div");
    rowEl.className = "acpmux-cols-row";
    rowEl.style.paddingLeft = "8px";
    rowEl.style.paddingRight = "8px";
    rowEl.style.columnGap = "6px";
    Object.defineProperty(rowEl, "clientWidth", { value: 260 });
    const nameEl = document.createElement("span");
    nameEl.className = "acpmux-cols-name";
    nameEl.textContent = "Particle-1 (Lil Cmux)";
    rowEl.appendChild(nameEl);
    if (withTag) {
      const tagEl = document.createElement("span");
      tagEl.className = "acpmux-cols-tag";
      tagEl.textContent = "Included · Non-ZDR (1.5x)";
      tagEl.getBoundingClientRect = () => ({ width: 140 }) as DOMRect;
      rowEl.appendChild(tagEl);
    }
    const checkEl = document.createElement("span");
    checkEl.className = "acpmux-cols-check";
    checkEl.getBoundingClientRect = () => ({ width: 14 }) as DOMRect;
    rowEl.appendChild(checkEl);
    document.body.appendChild(rowEl);
    return { rowEl, nameEl };
  };
  const plain = makeRow(false);
  const tagged = makeRow(true);
  expect(roomAround(tagged.nameEl, 268)).toBe(roomAround(plain.nameEl, 268));
});

// Leo 2026-12-08, on the Codex tab of a NIGHTLY: "does this also fix the ... weird shuffle aniation
// behaviour?" A pick re-sorted the tab (an older running model keeps its place among the top models,
// relevantModels.ts), and data landing after the menu opened re-sorted it too: the rows slid under the
// pointer, two drawn in one slot, so the next click hit another model.
const gpt = (name: string, efforts: string[] = ["low", "medium", "high", "xhigh"]) => model("codex", name, { efforts });
const codexRunningOlder: QuickFamily = {
  ...codex,
  models: [gpt("6.2 Sol"), gpt("6.2 Astra"), gpt("6.1 Terra"), gpt("6.1 Sol"), gpt("6 Luna"), gpt("6 Sol")],
};
// After a pick of 6.2 Astra the older 6.1 Sol folds below 6 Luna: the tab's fresh order.
const codexAfterPick: QuickFamily = {
  ...codex,
  models: [gpt("6.2 Sol"), gpt("6.2 Astra"), gpt("6.1 Terra"), gpt("6 Luna"), gpt("6.1 Sol"), gpt("6 Sol")],
};
const shownNames = () => rows().map((node) => node.querySelector(".acpmux-cols-name")?.textContent);
const rerender = async (calls: Calls, list: QuickFamily[], session: Session = {}) => {
  await act(async () => root!.render(<Harness calls={calls} list={list} startEffort="medium" session={session} />));
  await settle();
};
/// Rows laid out one under another, 28px each, in DOM order, as a browser draws the plain list; a gliding
/// row draws `--flip-dy` off its slot at the animation's start and reaches it at the end.
const stackedRows = (window: JSDOM["window"]) => {
  const proto = window.HTMLElement.prototype;
  const box = (top: number, height: number) =>
    ({ top, bottom: top + height, height, left: 0, right: 200, width: 200, x: 0, y: top, toJSON() {} }) as DOMRect;
  proto.getBoundingClientRect = function (this: HTMLElement) {
    if (!this.matches("[data-flip]")) return box(0, 0);
    const list = this.closest(".acpmux-cols-list");
    const index = list ? [...list.querySelectorAll("[data-flip]")].indexOf(this) : 0;
    return box(index * 28, 28);
  };
};
/// Every frame of the glides now running: no two rows ever share a pixel row.
const expectNoOverlapInAnyFrame = () => {
  const drawn = [...popup().querySelectorAll<HTMLElement>(".acpmux-cols-list [data-flip]")];
  for (let frame = 0; frame <= 10; frame++) {
    const progress = frame / 10;
    const tops = drawn.map((node) => {
      const slot = node.getBoundingClientRect().top;
      const dy = node.hasAttribute("data-flipping")
        ? Number.parseFloat(node.style.getPropertyValue("--flip-dy")) || 0
        : 0;
      return { name: node.textContent, top: slot + dy * (1 - progress) };
    });
    for (let a = 0; a < tops.length; a++)
      for (let b = a + 1; b < tops.length; b++)
        if (Math.abs(tops[a]!.top - tops[b]!.top) < 28)
          throw new Error(`frame ${frame}/10: "${tops[a]!.name}" and "${tops[b]!.name}" draw in one slot`);
  }
};

test("a pick that re-sorts the tab never moves a row while the menu is open; the next opening sorts afresh", async () => {
  const session: Session = { family: "codex", current: "codex-6.1 Sol" };
  const calls = await openMenu([claude, codexRunningOlder, gemini], "medium", undefined, session);
  const opened = shownNames();
  expect(opened).toEqual(["6.2 Sol", "6.2 Astra", "6.1 Terra", "6.1 Sol", "6 Luna", "6 Sol"]);
  await click(row("6.2 Astra"));
  await rerender(calls, [claude, codexAfterPick, gemini], { ...session, current: "codex-6.2 Astra" });
  expect(calls.open).toBe(true);
  expect(shownNames()).toEqual(opened);
  // The row under the pointer is still the one clicked, and the next click lands the row it names.
  await click(row("6 Luna"));
  expect(calls.picks.map((pick) => pick.id)).toEqual(["codex-6.2 Astra", "codex-6 Luna"]);
  expect(shownNames()).toEqual(opened);
  // Closed and opened again, the tab shows its fresh order.
  await click(chip());
  await click(chip());
  expect(shownNames()).toEqual(["6.2 Sol", "6.2 Astra", "6.1 Terra", "6 Luna", "6.1 Sol", "6 Sol"]);
});

test("data landing after the menu opened keeps the drawn order; a new model joins after its neighbour", async () => {
  const session: Session = { family: "codex", current: "codex-6.1 Sol" };
  const calls = await openMenu([claude, codexRunningOlder, gemini], "medium", undefined, session);
  const late: QuickFamily = {
    ...codexAfterPick,
    models: [...codexAfterPick.models.slice(0, 2), gpt("6.2 Nova"), ...codexAfterPick.models.slice(2)],
  };
  await rerender(calls, [claude, late, gemini], session);
  expect(shownNames()).toEqual(["6.2 Sol", "6.2 Astra", "6.2 Nova", "6.1 Terra", "6.1 Sol", "6 Luna", "6 Sol"]);
});

test("frames: no two model rows ever draw in one slot when a pick or late data re-sorts the tab", async () => {
  fakeLayout = stackedRows;
  const session: Session = { family: "codex", current: "codex-6.1 Sol" };
  const calls = await openMenu([claude, codexRunningOlder, gemini], "medium", undefined, session);
  expectNoOverlapInAnyFrame();
  await click(row("6.2 Astra"));
  await rerender(calls, [claude, codexAfterPick, gemini], { ...session, current: "codex-6.2 Astra" });
  expectNoOverlapInAnyFrame();
  expect(popup().querySelector("[data-flipping]")).toBeNull();
  await rerender(calls, [claude, codexRunningOlder, gemini], { ...session, current: "codex-6.2 Astra" });
  expectNoOverlapInAnyFrame();
});

// The person, 2026-12-14, on Grok's Opus 5.5 drawn with Minimal, None and Extra High dimmed: "for some of
// these, we should just not show it in the reasoning, if it is not an available effort to pick.. come on".
// The column lists the shown model's own levels only, and the next model's when the highlight moves.
test("the Reasoning column lists only the shown model's own levels, none of the tab's others", async () => {
  const wide: QuickFamily = {
    ...codex,
    models: [gpt("6.2 Sol"), gpt("6.1 Sol", ["low", "medium", "high", "xhigh", "max", "ultra"]), gpt("6 Luna")],
  };
  await openMenu([claude, wide, gemini], "medium", undefined, { family: "codex", current: "codex-6.2 Sol" });
  const shownLevels = () =>
    [...tune().querySelectorAll<HTMLElement>("[role=radio]")].map((node) => [
      node.querySelector(".acpmux-cols-name")?.textContent,
      node.getAttribute("aria-disabled") === "true",
    ]);
  // The running 6.2 Sol shows the session's levels alone: 6.1 Sol's Extra High, Max and Ultra are not its.
  const onRunning = shownLevels();
  expect(onRunning.map(([name]) => name)).toEqual(["Low", "Medium", "High"]);
  expect(onRunning.every(([, off]) => !off)).toBe(true);
  await press("ArrowDown");
  expect(row("6.1 Sol").hasAttribute("data-hl")).toBe(true);
  expect(shownLevels().map(([name]) => name)).toEqual(["Low", "Medium", "High", "Extra High", "Max", "Ultra"]);
  expect(shownLevels().every(([, off]) => !off)).toBe(true);
});

test("a level the shown model lacks is not listed, so nothing lands it", async () => {
  const calls = await openMenu();
  await click(tab("Codex"));
  await click(row("Sol"));
  const names = [...tune().querySelectorAll<HTMLElement>("[role=radio]")].map((node) => node.textContent);
  expect(names).not.toContain("Medium");
  expect(calls.picks.map((pick) => [pick.id, pick.effort])).toEqual([["codex-Sol", "low"]]);
  expect(calls.efforts).toEqual([]);
});

test("unsigned harness (accounts=none) keeps models/reasoning un-dimmed, reads No Claude account, and opens inline Add from footer", async () => {
  const calls = await openMenu(
    undefined,
    "medium",
    { state: "signedOut", source: "authCheck", evidenceAt: 1, harness: "claude", host: null },
    { accounts: { accounts: [], family: "claude" } },
  );
  const modelsList = popup().querySelector<HTMLElement>('.acpmux-cols-list[role="listbox"]')!;
  expect(modelsList.hasAttribute("data-unsigned")).toBe(false);
  expect(tune().hasAttribute("data-unsigned")).toBe(false);
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  expect(foot.hasAttribute("data-unsigned")).toBe(true);
  expect(foot.hasAttribute("data-split")).toBe(true);
  expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("No Claude account");
  expect(foot.querySelector(".acpmux-cols-profile-harness")).toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-add")?.textContent).toContain("Add account");
  // Models and reasoning stay crisp and selectable while unsigned; the top strip and footer handle sign-in.
  expect(rows().some((r) => r.getAttribute("aria-selected") === "true")).toBe(true);
  expect(levels().some((l) => l.checked === true)).toBe(true);
  // Clicking "+ Add account" in the footer opens inline Add Account directly inside the picker.
  await click(foot.querySelector<HTMLButtonElement>(".acpmux-cols-profile-add")!);
  expect(popup().querySelector('[data-testid="add-account-inline"]')).not.toBeNull();
  expect(calls.picks).toHaveLength(0);
});

test("isHarnessUnsigned flags conclusive refusals without false positives on macOS keychain unknown or active routes", async () => {
  const { isHarnessUnsigned, boundFamilyRoutes } = await import("./signIn");
  const unknownAuth = { state: "unknown" as const, source: "none" as const, evidenceAt: null, harness: "claude" };
  const signedOutAuth = { state: "signedOut" as const, source: "turn" as const, evidenceAt: 1, harness: "claude" };
  // Auth::Unknown (macOS Keychain CLIs like Claude and Antigravity) is never a refusal.
  expect(isHarnessUnsigned("claude", unknownAuth, { claude: "unknown" }, { local: true })).toBe(false);
  expect(isHarnessUnsigned("claude", unknownAuth, { claude: "signedIn" }, { local: true })).toBe(false);
  // Conclusive signedOut / expired health or sessionAuth verdicts are flagged unless an active route covers the family.
  expect(isHarnessUnsigned("claude", unknownAuth, { claude: "signedOut" }, { local: true })).toBe(true);
  expect(isHarnessUnsigned("claude", unknownAuth, { claude: "expired" }, { local: true })).toBe(true);
  expect(isHarnessUnsigned("claude", signedOutAuth, { claude: "unknown" }, { local: true })).toBe(true);
  expect(isHarnessUnsigned("claude", unknownAuth, { claude: "signedOut" }, { local: true, hasActiveRoute: true })).toBe(
    false,
  );
  expect(
    isHarnessUnsigned("claude", { ...unknownAuth, state: "ready" }, { claude: "signedOut" }, { local: true }),
  ).toBe(false);
  expect(
    isHarnessUnsigned(
      "claude",
      { ...unknownAuth, routeId: "anthropic-work" },
      { claude: "signedOut" },
      { local: true },
    ),
  ).toBe(false);
  expect(isHarnessUnsigned("claude-sr2", unknownAuth, { claude: "signedOut" }, { local: true })).toBe(false);
  expect(isHarnessUnsigned("claude", unknownAuth, { claude: "signedOut" }, { local: false })).toBe(false);
  expect(isHarnessUnsigned("claude", unknownAuth, { claude: "signedOut" }, { local: true, pending: true })).toBe(false);
  expect(isHarnessUnsigned("claude", unknownAuth, {}, { local: true })).toBe(false);
  const bound = boundFamilyRoutes({
    routes: [
      { id: "claude-token", enabled: true, families: ["claude"] },
      { id: "codex-off", enabled: false, families: ["codex"] },
      { id: "antigravity-2", enabled: true, signedIn: true, families: ["antigravity"] },
      { id: "gemini-out", enabled: true, signedIn: false, families: ["gemini"] },
    ],
    bindings: { families: { claude: "claude-token", codex: "codex-off", gemini: "gemini-out" } },
  });
  expect(bound.has("claude")).toBe(true);
  expect(bound.has("codex")).toBe(false);
  expect(bound.has("antigravity")).toBe(true);
  expect(bound.has("gemini")).toBe(false);
});

test("UnsignedTopStrip renders lead/detail with Switch model and Add account actions", async () => {
  const { UnsignedTopStrip } = await import("./UnsignedTopStrip");
  const { registerAddAccountOpener, registerPicker } = await import("./pickerOpeners");
  let pickerOpened = 0;
  let addOpened = 0;
  const stopPicker = registerPicker("Model", () => {
    pickerOpened += 1;
  });
  const stopAdd = registerAddAccountOpener(() => {
    addOpened += 1;
  });
  const host = installDom();
  root = createRoot(host);
  try {
    await act(async () => {
      root!.render(<UnsignedTopStrip lead="No Claude account connected." detail="Add an account to send messages." />);
    });
    const alert = host.querySelector<HTMLElement>('.acpmux-composer-remote-note[role="alert"]');
    expect(alert).not.toBeNull();
    expect(alert?.textContent).toContain("No Claude account connected.");
    expect(alert?.textContent).toContain("Add an account to send messages.");
    const buttons = [...host.querySelectorAll<HTMLButtonElement>("button")];
    expect(buttons.map((b) => b.textContent)).toEqual(["Switch model", "Add account"]);
    await click(buttons[0]!);
    expect(pickerOpened).toBe(1);
    await click(buttons[1]!);
    expect(addOpened).toBe(1);
  } finally {
    stopPicker();
    stopAdd();
  }
});

test("footer defaults built-in CLI login label to discovered email address instead of CLI login", async () => {
  const { rememberAccountEmails, setAccountLabel } = await import("../../pages/shared/accountLabels");
  rememberAccountEmails({ "codex-login": "lucas@manaflow.ai" });
  try {
    await openMenu([claude, codex], "medium", undefined, {
      family: "codex",
      current: "codex-Sol",
      accounts: { accounts: [], family: "codex" },
    });
    const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
    expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("lucas@manaflow.ai");
    // A custom label overrides the email default.
    await act(async () => {
      setAccountLabel("codex-login", "Work Codex");
    });
    await settle();
    expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("Work Codex");
  } finally {
    setAccountLabel("codex-login", null);
    rememberAccountEmails({ "codex-login": null });
  }
});

test("openAddAccount opens a closed model picker directly to the inline Add Account panel", async () => {
  const { openAddAccount } = await import("./pickerOpeners");
  await openMenu(
    undefined,
    "medium",
    { state: "signedOut", source: "authCheck", evidenceAt: 1, harness: "claude", host: null },
    { accounts: { accounts: [], family: "claude" } },
  );
  // Close the picker via Escape, then invoke openAddAccount() as the below-composer button does.
  await press("Escape");
  expect(document.querySelector(".acpmux-cols")).toBeNull();
  let opened = false;
  await act(async () => {
    opened = openAddAccount();
  });
  await settle();
  expect(opened).toBe(true);
  expect(popup().querySelector('[data-testid="add-account-inline"]')).not.toBeNull();
});

test("unsigned Claude Code footer never repeats Claude Code before No Claude account even when logInLabel is set", async () => {
  const claudeWithLoginLabel: QuickFamily = {
    ...claudeCode,
    logIn: () => undefined,
    logInLabel: SIGN_IN_CLAUDE,
  };
  await openMenu(
    [claudeWithLoginLabel, codex],
    "medium",
    { state: "signedOut", source: "authCheck", evidenceAt: 1, harness: "claude", host: null },
    { accounts: { accounts: [], family: "claude" } },
  );
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  expect(foot.querySelector(".acpmux-cols-profile-harness")).toBeNull();
  expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("No Claude account");
  expect(foot.querySelector(".acpmux-cols-profile-bar")?.getAttribute("title")).toBe("No Claude account");
});

test("Codex accounts view hides internal acp and app-server transports and the Harness section when SR2 is absent", async () => {
  const codexAcp: QuickFamily = {
    ...codex,
    id: "codex-acp",
    name: "Codex (acp)",
  };
  const codexAppServer: QuickFamily = {
    ...codex,
    id: "codex-app-server",
    name: "Codex (app-server)",
  };
  await openMenu([claude, codex, codexAcp, codexAppServer], "medium", undefined, {
    family: "codex",
    current: "codex-Sol",
    accounts: { accounts: [], family: "codex" },
  });
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  // Single account keeps the clean split + Add account footer instead of counting transport routes.
  expect(foot.hasAttribute("data-split")).toBe(true);
  await openCard();
  const panel = accountsPanel()!;
  expect(panel.querySelector('[role="group"][aria-label="Harness"]')).toBeNull();
  expect(panel.textContent).not.toContain("Codex (acp)");
  expect(panel.textContent).not.toContain("Codex (app-server)");
  expect(panel.textContent).not.toContain("Accounts on Codex");
});

test("open model picker tracks vertical chip moves on composer resize while keeping horizontal anchor pinned", async () => {
  const callbacks: ResizeObserverCallback[] = [];
  const observed: Element[] = [];
  const prevResizeObserver = (globalThis as Record<string, unknown>).ResizeObserver;
  class FakeResizeObserver {
    private cb: ResizeObserverCallback;
    constructor(cb: ResizeObserverCallback) {
      this.cb = cb;
      callbacks.push(cb);
    }
    observe(el: Element) {
      observed.push(el);
    }
    unobserve() {}
    disconnect() {}
  }
  (globalThis as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
  try {
    let chipRect = { x: 400, y: 200, left: 400, top: 200, right: 520, bottom: 226, width: 120, height: 26 };
    await openMenu([claude, codex], "medium", undefined, {
      family: "claude",
      current: "claude-Opus",
      accounts: { accounts: [], family: "claude" },
    });
    const chipEl = chip();
    const box = chipEl.parentElement!;
    box.classList.add("nt-box");
    chipEl.getBoundingClientRect = () => ({ ...chipRect, toJSON: () => chipRect }) as DOMRect;

    // Close and reopen so the observer binds to `.nt-box` and pins initial bounds.
    await press("Escape");
    callbacks.length = 0;
    observed.length = 0;
    await click(chipEl);
    expect(observed).toContain(box);

    // Simulate a 38px vertical shift AND a 24px horizontal width rename while the menu stays open.
    chipRect = { x: 376, y: 238, left: 376, top: 238, right: 520, bottom: 264, width: 144, height: 26 };
    await act(async () => {
      for (const cb of callbacks) cb([], {} as ResizeObserver);
    });
    await settle();

    expect(popup()).not.toBeNull();
    expect(chipEl.getBoundingClientRect().top).toBe(238);
  } finally {
    if (prevResizeObserver === undefined) delete (globalThis as Record<string, unknown>).ResizeObserver;
    else (globalThis as Record<string, unknown>).ResizeObserver = prevResizeObserver;
  }
});

test("duplicate-email CLI login and subscription collapse into one row, keep single-account footer, and API key stays separate", async () => {
  await openMenu([claude, codex], "medium", undefined, {
    family: "codex",
    current: "codex-Sol",
    accounts: {
      family: "codex",
      active: "chatgpt-2",
      scope: "family",
      builtins: { codex: { email: "lucas@cmux.dev", signedIn: true } },
      accounts: [
        {
          id: "chatgpt-2",
          name: "ChatGPT 2",
          kind: "direct-subscription",
          email: "lucas@cmux.dev",
          signedIn: true,
        },
      ],
    },
  });
  // Merged into 1 email account -> Quiet Footer Swap keeps the split + Add account button.
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  expect(foot.hasAttribute("data-split")).toBe(true);
  expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("lucas@cmux.dev");
  await openCard();
  const names = [
    ...accountsPanel()!.querySelectorAll(".acpmux-cols-accounts-body [role=button] .acpmux-cols-name"),
  ].map((node) => node.textContent);
  expect(names).toEqual(["lucas@cmux.dev"]);
});

test("merged email row picks the healthiest working method while API keys with the same email stay separate", async () => {
  const calls = await openMenu([claude, codex], "medium", undefined, {
    family: "codex",
    current: "codex-Sol",
    accounts: {
      family: "codex",
      active: "work-sub",
      scope: "chat",
      builtins: { codex: { email: "lucas@cmux.dev", signedIn: true } },
      accounts: [
        {
          id: "work-sub",
          name: "Work",
          kind: "direct-subscription",
          email: "work@acme.com",
          signedIn: true,
        },
        {
          id: "chatgpt-broken",
          name: "ChatGPT 2",
          kind: "direct-subscription",
          email: "lucas@cmux.dev",
          signedIn: false,
        },
        {
          id: "api-key",
          name: "API key",
          kind: "direct-api-key",
          email: "lucas@cmux.dev",
          signedIn: true,
        },
      ],
    },
  });
  await openCard();
  const rows = [...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-accounts-body [role=button]")];
  expect(rows.map((node) => node.querySelector(".acpmux-cols-name")?.textContent)).toEqual([
    "Work",
    "lucas@cmux.dev",
    "API key",
  ]);
  // Picking lucas@cmux.dev chooses built-in (routeId: null) because built-in is signedIn while chatgpt-broken is not.
  await click(rows[1]!);
  expect(calls.routes).toEqual([null]);
  expect(calls.defaults).toEqual(["codex:null"]);
});

test("switching back to built-in is enabled when scope is family and clears family default", async () => {
  const familyCalls = await openMenu([claude, codex], "medium", undefined, {
    family: "claude",
    accounts: {
      family: "claude",
      active: "max",
      scope: "family",
      accounts: [{ id: "max", name: "Max", kind: "direct-subscription" }],
    },
  });
  await openCard();
  const builtinRow = [
    ...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-accounts-body [role=button]"),
  ].find((node) => node.querySelector(".acpmux-cols-name")?.textContent === "CLI login")!;
  expect(builtinRow.getAttribute("aria-disabled")).toBeNull();
  await click(builtinRow);
  expect(familyCalls.routes).toEqual([null]);
  expect(familyCalls.defaults).toEqual(["claude:null"]);
});

test("switching back to built-in stays disabled when scope is workspace", async () => {
  await openMenu([claude, codex], "medium", undefined, {
    family: "claude",
    accounts: {
      family: "claude",
      active: "max",
      scope: "workspace",
      accounts: [{ id: "max", name: "Max", kind: "direct-subscription" }],
    },
  });
  await openCard();
  const wsBuiltin = [
    ...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-accounts-body [role=button]"),
  ].find((node) => node.querySelector(".acpmux-cols-name")?.textContent === "CLI login")!;
  expect(wsBuiltin.getAttribute("aria-disabled")).toBe("true");
});

test("failed account switch stays in the accounts view showing the error message", async () => {
  await openMenu([claude, codex], "medium", undefined, { failSwitch: true });
  await openCard();
  const work = [...accountsPanel()!.querySelectorAll<HTMLElement>("[role=button]")].find((node) =>
    node.textContent?.includes("Work key"),
  )!;
  await click(work);
  expect(accountsPanel()).not.toBeNull();
  expect(accountsPanel()!.textContent).toContain("Couldn’t switch account");
});

test("onAdded auto-binds the newly added route when unsigned and triggers recheckAuth", async () => {
  const calls = await openMenu(
    [claude, codex],
    "medium",
    { state: "signedOut", source: "authCheck", evidenceAt: 1, harness: "claude", host: null },
    {
      family: "claude",
      accounts: { accounts: [], family: "claude" },
      signInCtx: { signedOut: { claude: "claude login" }, harnessAuth: { claude: "signedOut" } },
    },
  );
  await click(popup().querySelector<HTMLButtonElement>(".acpmux-cols-profile-add")!);
  const inlineAdd = popup().querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  await click(inlineAdd.querySelector<HTMLButtonElement>('button[type="submit"]')!);
  expect(calls.added).toHaveLength(1);
  expect(calls.routes).toEqual([calls.added[0]!.id]);
  expect(calls.defaults).toEqual([`claude:${calls.added[0]!.id}`]);
  expect(calls.recheckAuthCalls).toBe(1);
});

test("New Tab lists and switches family accounts via listFamily and setDefault without a sessionId", async () => {
  const calls = await openMenu([claude, codex], "medium", undefined, {
    family: "codex",
    current: "codex-Sol",
    noSessionId: true,
    listFamily: (family) => ({
      family,
      active: "work-codex",
      scope: "family",
      ids: ["work-codex", "personal-codex", "codex-login"],
      accounts: [
        { id: "work-codex", name: "Work Codex", kind: "direct-subscription" },
        { id: "personal-codex", name: "Personal Codex", kind: "direct-subscription" },
      ],
    }),
  });
  expect(calls.listFamilyCalls).toEqual(["codex"]);
  expect(profileFooter()!.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("Work Codex");
  await openCard();
  const personal = [...accountsPanel()!.querySelectorAll<HTMLElement>("[role=button]")].find((node) =>
    node.textContent?.includes("Personal Codex"),
  )!;
  await click(personal);
  expect(calls.routes).toEqual([]);
  expect(calls.defaults).toEqual(["codex:personal-codex"]);
  expect(accountsPanel()).toBeNull();
  // The footer names the picked account at once, and the rows keep their order while the menu
  // stays open: only the check moves.
  expect(profileFooter()!.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("Personal Codex");
  await openCard();
  const rows = [...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-acct-row")];
  expect(rows.map((row) => row.querySelector(".acpmux-cols-name")?.textContent)).toEqual([
    "Work Codex",
    "CLI login",
    "Personal Codex",
  ]);
  expect(rows[2]!.hasAttribute("data-current")).toBe(true);
});

test("rapid family account picks keep the latest selection and ignore an earlier refusal", async () => {
  let failFirst: () => void = () => {};
  let finishSecond: () => void = () => {};
  let cancelFirst: () => void = () => {};
  const calls = await openMenu([claude, codex], "medium", undefined, {
    family: "codex",
    current: "codex-Sol",
    noSessionId: true,
    listFamily: (family) => ({
      family,
      active: "initial",
      scope: "family",
      accounts: [
        { id: "initial", name: "Initial", kind: "direct-subscription" },
        { id: "first", name: "First account", kind: "direct-subscription" },
        { id: "second", name: "Second account", kind: "direct-subscription" },
      ],
    }),
    setDefault: (_family, routeId) => new Promise<void>((resolve, reject) => {
      if (routeId === "first") {
        failFirst = () => reject(new Error("route.unavailable"));
        cancelFirst = resolve;
      } else finishSecond = resolve;
    }),
  });
  const chooseAccount = async (name: string) => {
    await openCard();
    const accountRow = [...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-acct-row")].find(
      (node) => node.querySelector(".acpmux-cols-name")?.textContent === name,
    )!;
    await click(accountRow);
  };
  const activeName = () => profileFooter()!.querySelector(".acpmux-cols-profile-name")?.textContent;
  try {
    await chooseAccount("First account");
    expect(activeName()).toBe("First account");
    await chooseAccount("Second account");
    expect(activeName()).toBe("Second account");
    expect(calls.defaults).toEqual(["codex:first"]);
    await act(async () => failFirst());
    await settle();
    expect(calls.defaults).toEqual(["codex:first", "codex:second"]);
    expect(accountsPanel()).toBeNull();
    expect(activeName()).toBe("Second account");
    await act(async () => finishSecond());
    await settle();
    expect(activeName()).toBe("Second account");
    expect(accountsPanel()).toBeNull();
  } finally {
    await act(async () => cancelFirst());
    await act(async () => finishSecond());
  }
});

// The shared ordering helper is exercised through the actual React hook, with
// read replies capturing the binding at request time and writes committing only
// when released. It may issue a replacement read when an old one is invalidated.
for (const binding of ["family", "chat"] as const) {
  test(`a stale ${binding} list cannot overwrite a newer pick`, async () => {
    const container = installDom();
    const family = `account-order-fixture-${binding}`;
    let committed = "a";
    const reads: { active: string; reply: () => void }[] = [];
    const writes: (() => void)[] = [];
    const snapshot = (active: string): ChatAccountList => ({
      accounts: ["a", "b", "c"].map((id) => ({ id, name: id })),
      family,
      active,
      scope: binding,
    });
    const read = () => {
      const active = committed;
      return new Promise<ChatAccountList>((resolve) => {
        reads.push({ active, reply: () => resolve(snapshot(active)) });
      });
    };
    const write = (routeId: string | null) => new Promise<void>((resolve) => {
      writes.push(() => { committed = routeId ?? ""; resolve(); });
    });
    const accounts: ChatAccounts = {
      list: read,
      listFamily: read,
      set: (_sessionId, routeId) => write(routeId),
      setDefault: binding === "family" ? (_family, routeId) => write(routeId) : async () => {},
    };
    const account = binding === "chat" ? { sessionId: family, accounts } : { family, accounts };
    function Reader() {
      const state = useAccountList(true, account, family);
      return (
        <>
          <span data-testid="active">{state.list?.active}</span>
          <button data-testid="reload" onClick={state.reload}>Reload</button>
          <button data-testid="pick-b" onClick={() => void state.pick("b")}>B</button>
          <button data-testid="pick-c" onClick={() => void state.pick("c")}>C</button>
        </>
      );
    }
    const press = (id: string) => click(container.querySelector<HTMLElement>(`[data-testid="${id}"]`)!);
    const active = () => container.querySelector('[data-testid="active"]')?.textContent;
    const releaseReads = async (from: number) => {
      await act(async () => reads.slice(from).forEach((entry) => entry.reply()));
      await settle();
    };
    try {
      await act(async () => {
        root = createRoot(container);
        root.render(<Reader />);
      });
      await settle();
      expect(reads).toHaveLength(1);
      await releaseReads(0);
      expect(active()).toBe("a");

      await press("reload");
      expect(reads).toHaveLength(2);
      await press("pick-b");
      expect(active()).toBe("b");
      expect(writes).toHaveLength(1);
      await act(async () => writes[0]!());
      await settle();
      await releaseReads(2);
      await act(async () => reads[1]!.reply());
      await settle();
      await releaseReads(2);
      expect(active()).toBe("b");

      const beforeRefresh = reads.length;
      await press("pick-c");
      expect(active()).toBe("c");
      await press("reload");
      expect(reads).toHaveLength(beforeRefresh);
      expect(writes).toHaveLength(2);
      await act(async () => writes[1]!());
      await settle();
      expect(reads.length).toBeGreaterThan(beforeRefresh);
      expect(reads.slice(beforeRefresh).every((entry) => entry.active === "c")).toBe(true);
      await releaseReads(beforeRefresh);
      expect(active()).toBe("c");
    } finally {
      await act(async () => writes.forEach((release) => release()));
      await releaseReads(0);
    }
  });
}

test("active added route or activeFamilyRoutes prevents signed-out built-in note from marking codex-app-server unsigned", async () => {
  const codexAppServer: QuickFamily = {
    ...codex,
    id: "codex-app-server",
    name: "Codex",
    accountFamily: "codex",
    note: "Signed out",
    logIn: () => undefined,
  };
  await openMenu([claude, codexAppServer], "medium", undefined, {
    family: "codex-app-server",
    current: "codex-Sol",
    accounts: {
      family: "codex",
      active: "chatgpt-2",
      scope: "family",
      accounts: [{ id: "chatgpt-2", name: "lucas@cmux.dev", kind: "chatgpt-plan", signedIn: true }],
    },
    signInCtx: {
      harnessAuth: { "codex-app-server": "signedOut", codex: "signedOut" },
      activeFamilyRoutes: new Set(["codex"]),
    },
  });
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  expect(foot.hasAttribute("data-unsigned")).toBe(false);
  expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("lucas@cmux.dev");
});

test("footer keeps harness name before an email starting with the brand name and shows email under custom route labels", async () => {
  const { setAccountLabel } = await import("../../pages/shared/accountLabels");
  try {
    await openMenu([claude, codex], "medium", undefined, {
      family: "claude",
      accounts: {
        family: "claude",
        active: "c1",
        scope: "chat",
        accounts: [{ id: "c1", name: "Claude 2", kind: "direct-subscription", email: "claude@company.com" }],
      },
    });
    const foot = profileFooter()!;
    expect(foot.querySelector(".acpmux-cols-profile-harness")?.textContent).toBe("Claude");
    expect(foot.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("claude@company.com");

    await act(async () => {
      setAccountLabel("c1", "Work");
    });
    await settle();
    await openCard();
    expect(accountsPanel()!.querySelector("[data-current] .acpmux-cols-name")?.textContent).toBe("Work");
    expect(accountsPanel()!.querySelector("[data-current] .acpmux-cols-acct-sub")?.textContent).toBe(
      "claude@company.com",
    );
  } finally {
    setAccountLabel("c1", null);
  }
});

test("openAddAccount while menu is open on another tab switches back to the chat's harness before opening Add Account", async () => {
  const { openAddAccount } = await import("./pickerOpeners");
  await openMenu([claude, codex], "medium", undefined, {
    family: "claude",
    accounts: { accounts: [], family: "claude" },
  });
  await click(tab("Codex"));
  expect(popup().querySelector('[data-testid="add-account-inline"]')).toBeNull();
  await act(async () => {
    openAddAccount();
  });
  await settle();
  const inlineAdd = popup().querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  expect(inlineAdd).not.toBeNull();
  expect(inlineAdd.querySelector(".acpmux-add-account-subtitle")?.textContent).toBe("Add Claude account");
});

test("UnsignedTopStrip stops pointerdown/mousedown propagation on Switch model to prevent outside-press bounce", async () => {
  const { UnsignedTopStrip } = await import("./UnsignedTopStrip");
  const host = installDom();
  root = createRoot(host);
  let docPointerDowns = 0;
  let docMouseDowns = 0;
  const onDocPointer = () => {
    docPointerDowns += 1;
  };
  const onDocMouse = () => {
    docMouseDowns += 1;
  };
  document.addEventListener("pointerdown", onDocPointer);
  document.addEventListener("mousedown", onDocMouse);
  try {
    await act(async () => {
      root!.render(<UnsignedTopStrip lead="No Claude account connected." detail="Add an account to send messages." />);
    });
    const switchBtn = host.querySelector<HTMLButtonElement>(".acpmux-unsigned-strip-ghost")!;
    await act(async () => {
      switchBtn.dispatchEvent(new dom!.window.Event("pointerdown", { bubbles: true }));
      switchBtn.dispatchEvent(new dom!.window.Event("mousedown", { bubbles: true }));
    });
    expect(docPointerDowns).toBe(0);
    expect(docMouseDowns).toBe(0);
  } finally {
    document.removeEventListener("pointerdown", onDocPointer);
    document.removeEventListener("mousedown", onDocMouse);
  }
});

test("signed-out Codex with in-place signIn opens AddAccountPanel instead of stealing focus to a terminal login", async () => {
  let terminalLogins = 0;
  const codexSignedOut: QuickFamily = {
    ...codex,
    accountFamily: "codex",
    note: "Signed out",
    logIn: () => {
      terminalLogins += 1;
    },
    logInLabel: "Sign in to Codex",
  };
  await openMenu([codexSignedOut, claude], "medium", undefined, {
    family: "codex",
    accounts: { accounts: [], family: "codex" },
    accountSignIn: { run: async () => ({ ok: true, value: {} }) },
  });
  await click(profileFooter()!);
  const inlineAdd = popup().querySelector<HTMLElement>('[data-testid="add-account-inline"]');
  expect(inlineAdd).not.toBeNull();
  expect(inlineAdd?.querySelector(".acpmux-add-account-subtitle")?.textContent).toBe("Add ChatGPT account");
  expect(terminalLogins).toBe(0);
});

test("subscription rows show no plan line (not the plan, Subscription or OAuth)", async () => {
  await openMenu([claude, codex], "medium", undefined, {
    family: "claude",
    accounts: {
      family: "claude",
      active: "c1",
      scope: "chat",
      accounts: [
        { id: "c1", name: "Claude 2", kind: "direct-subscription", email: "ultra@cmux.dev", plan: "max_20x" },
        { id: "c2", name: "Claude 3", kind: "direct-subscription", email: "sub@cmux.dev" },
      ],
    },
  });
  await openCard();
  // The plan stays in Settings > Models; the picker lists accounts by email only.
  expect(accountsPanel()!.querySelector("[data-current] .acpmux-cols-acct-sub")).toBeNull();
  expect(accountsPanel()!.textContent).not.toContain("Claude Ultra");
  const subRow = [...accountsPanel()!.querySelectorAll<HTMLElement>(".acpmux-cols-acct-row")].find(
    (row) => row.querySelector(".acpmux-cols-name")?.textContent === "sub@cmux.dev",
  );
  expect(subRow?.querySelector(".acpmux-cols-acct-sub")).toBeNull();
  expect(accountsPanel()!.textContent).not.toContain("Subscription");
  expect(accountsPanel()!.textContent).not.toContain("OAuth");
});

test("running model keeps its catalog reasoning levels when the session has not reported effort yet", async () => {
  const antigravity: QuickFamily = {
    id: "antigravity",
    name: "Antigravity",
    mark: "gemini",
    accountFamily: "antigravity",
    models: [model("antigravity", "Gemini 4 Neon", { efforts: ["low", "medium", "high", "xhigh"] })],
    more: [],
  };
  const calls = await openMenu([antigravity, claude], "medium", undefined, {
    family: "antigravity",
    current: "antigravity-Gemini 4 Neon",
    noEffort: true,
    landsPicks: true,
  });
  expect(tune().querySelector(".acpmux-cols-none")).toBeNull();
  expect(levels().map((choice) => choice.name)).toEqual(["Low", "Medium", "High", "Extra High"]);
  // Clicking a fallback level still lands through onModelEffort while the live effort option is absent.
  const highRow = [...tune().querySelectorAll<HTMLElement>("[role=radio]")].find(
    (node) => node.querySelector(".acpmux-cols-name")?.textContent === "High",
  )!;
  await click(highRow);
  expect(calls.efforts).toEqual(["high"]);
});

// Antigravity signs in through its own CLI (`agy acp --login`): a footer reading "No Antigravity account" with a
// chevron opened an accounts view with nothing to pick (2026-12-16). Not connected, the footer is its Log in.
const antigravity: QuickFamily = {
  id: "antigravity",
  name: "Antigravity",
  accountFamily: "antigravity",
  loginCommand: "agy acp --login",
  models: [model("antigravity", "Gemini 4 Neon")],
  more: [],
};

test("a signed-out Antigravity footer offers Log in, which runs agy's own login", async () => {
  const logins: [string, string][] = [];
  await openMenu([antigravity, claude], "medium", undefined, {
    family: "antigravity",
    current: "antigravity-Gemini 4 Neon",
    accounts: { accounts: [], family: "antigravity" },
    signInCtx: {
      harnessAuth: { antigravity: "signedOut" },
      logIn: (harness: string, command: string) => {
        logins.push([harness, command]);
      },
    },
  });
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  const bar = foot.querySelector<HTMLElement>(".acpmux-cols-profile-bar")!;
  expect(bar.hasAttribute("data-log-in")).toBe(true);
  expect(bar.querySelector(".acpmux-cols-profile-name")?.textContent).toBe("Log In");
  expect(foot.textContent).not.toContain("No Antigravity account");
  // A button that acts, not a row that opens an empty accounts view.
  expect(bar.querySelector(".acpmux-cols-profile-right")).toBeNull();
  await click(bar);
  expect(logins).toEqual([["antigravity", "agy acp --login"]]);
  // The login runs in its terminal: the menu closes, no empty accounts view opened.
  expect(document.querySelector(".acpmux-cols-accounts")).toBeNull();
});

test("an Antigravity tab with no models yet and no health read never claims No Antigravity account", async () => {
  const unprobed: QuickFamily = { ...antigravity, models: [] };
  await openMenu([unprobed, claude], "medium", undefined, {
    family: "antigravity",
    current: null,
    accounts: { accounts: [], family: "antigravity" },
    signInCtx: { logIn() {} },
  });
  const foot = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot")!;
  expect(foot.textContent).not.toContain("No Antigravity account");
  expect(foot.querySelector("[data-log-in]")).toBeNull();
});

test("a signed-out Antigravity footer's Log In signs in in place when acpmux can, never in a terminal", async () => {
  const logins: string[] = [];
  await openMenu([antigravity, claude], "medium", undefined, {
    family: "antigravity",
    current: "antigravity-Gemini 4 Neon",
    accounts: { accounts: [], family: "antigravity" },
    accountSignIn: { run: async () => ({ ok: true, value: {} }) },
    signInCtx: {
      harnessAuth: { antigravity: "signedOut" },
      logIn: (harness: string) => {
        logins.push(harness);
      },
    },
  });
  const bar = popup().querySelector<HTMLElement>(".acpmux-cols-profile-foot .acpmux-cols-profile-bar")!;
  expect(bar.hasAttribute("data-log-in")).toBe(true);
  await click(bar);
  expect(popup().querySelector('[data-testid="add-account-inline"]')).not.toBeNull();
  expect(logins).toEqual([]);
});
