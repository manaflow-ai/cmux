import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "../../../test/support/domTeardown";
import type { ModelPickerProps } from "./modelPickerLayout";
import { SignInContext, type SignIn } from "./signIn";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    ShadowRoot: dom.window.ShadowRoot,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    CSSStyleSheet: dom.window.CSSStyleSheet,
    DocumentFragment: dom.window.DocumentFragment,
    SVGElement: dom.window.SVGElement,
    HTMLTemplateElement: dom.window.HTMLTemplateElement,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu, .acpmux-cols, .acpmux-mp")) {
    popup.remove();
  }
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

type Entry = ModelPickerProps["catalog"][number];

const claude: Entry = {
  id: "claude",
  name: "Claude Code",
  models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }],
};

const settle = () => act(async () => void (await new Promise((resolve) => setTimeout(resolve, 0))));

const action = (popup: HTMLElement, label: RegExp) =>
  [...popup.querySelectorAll<HTMLElement>('button, [role="button"], [role="menuitem"]')].find((row) =>
    label.test(
      ((row.querySelector(".acpmux-cols-name, .acpmux-menu-label")?.textContent ?? row.textContent) || "").trim(),
    ),
  );

async function mountPicker({
  entries,
  harness = "claude",
  full = false,
  signedOut,
  signIn,
  catalogRefreshStatus = "idle",
  onAddAgent,
  sessionAuth,
  onHarness,
  onRefresh,
}: {
  entries: Entry[];
  harness?: string;
  full?: boolean;
  signedOut?: Readonly<Record<string, string>>;
  signIn?: Partial<SignIn>;
  catalogRefreshStatus?: "idle" | "fetching" | "updated" | "error";
  onAddAgent?: () => void;
  sessionAuth?: ModelPickerProps["sessionAuth"];
  onHarness?: (id: string) => void;
  onRefresh?: () => void;
}) {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("./ModelPicker");
  const logins: [string, string][] = [];
  root = createRoot(host);
  const ctxValue: SignIn | undefined = signIn
    ? {
        signedOut: signedOut ?? {},
        logIn: (h, cmd) => void logins.push([h, cmd]),
        ...signIn,
      }
    : undefined;
  const picker = (
    <ModelPicker
      catalog={entries}
      harness={harness}
      label="Model"
      efforts={[]}
      recents={[]}
      quick={full ? undefined : {}}
      onLand={() => undefined}
      onEffort={() => undefined}
      onHarness={onHarness ?? (() => undefined)}
      onLogIn={(h, cmd) => void logins.push([h, cmd])}
      {...(onAddAgent ? { onAddAgent } : {})}
      {...(signedOut ? { signedOut } : {})}
      {...(sessionAuth ? { sessionAuth } : {})}
      catalogRefresh={{ status: catalogRefreshStatus, refresh: onRefresh ?? (() => undefined) }}
    />
  );
  await act(async () =>
    root!.render(ctxValue ? <SignInContext.Provider value={ctxValue}>{picker}</SignInContext.Provider> : picker),
  );
  await settle();
  const open = async (tabName?: string) => {
    await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
    await settle();
    const doc = dom.window.document;
    if (tabName) {
      const tab = full
        ? [...doc.querySelectorAll<HTMLElement>(".acpmux-mp button")].find((b) =>
            (b.getAttribute("aria-label") ?? b.title ?? "").startsWith(tabName),
          )
        : [...doc.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].find(
            (b) => b.getAttribute("aria-label") === tabName,
          );
      expect(tab, `${tabName}'s tab`).toBeDefined();
      await act(async () => tab!.click());
      await settle();
    }
    return doc.querySelector<HTMLElement>(".acpmux-cols, .acpmux-mp")!;
  };
  return { logins, open, chip: () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')! };
}

test("unknownUntilFetched preserves signInRefusal instead of turning it into checking", async () => {
  const { unknownUntilFetched } = await import("./catalog");
  const out = unknownUntilFetched([
    {
      id: "kiro",
      name: "Kiro",
      models: [],
      unavailable: "Authentication required",
      probeFailed: true,
      signInRefusal: true,
    },
  ]);
  expect(out[0]).toMatchObject({
    id: "kiro",
    unavailable: "Authentication required",
    signInRefusal: true,
  });
  expect(out[0]?.checking).toBeUndefined();
});

test("normalizeCatalog and mergeModelCatalog prioritize probeSignIn over probeChecking even without probeError", async () => {
  const { normalizeCatalog } = await import("./direct/catalog");
  const { mergeModelCatalog } = await import("./modelCatalog");
  const names = {
    harnesses: {
      kiro: { argv: ["kiro-cli", "acp"], family: "kiro", probeChecking: true, probeSignIn: true },
    },
  };
  const norm = normalizeCatalog(names);
  expect(norm[0]?.signInRefusal).toBe(true);
  expect(norm[0]?.checking).toBeUndefined();

  const merged = mergeModelCatalog(
    { harnesses: { omp: { argv: ["omp"], family: "omp" } } },
    { harnesses: [{ harness: "omp", models: [], probeChecking: true, probeSignIn: true }] },
  );
  expect(merged[0]?.signInRefusal).toBe(true);
  expect(merged[0]?.checking).toBeUndefined();
});

for (const [id, name, expectedLogin] of [
  ["kiro", "Kiro", "kiro-cli login"],
  ["omp", "oh-my-pi", "omp login"],
  ["copilot", "GitHub Copilot", "cmux harness login copilot"],
  ["github-copilot", "GitHub Copilot", "opencode auth login --provider github-copilot"],
  ["cursor", "Cursor", "cursor-agent login"],
  ["grok", "Grok", "grok login --device-auth"],
  ["hermes", "Hermes", "hermes model"],
  ["openclaw", "OpenClaw", "openclaw onboard"],
  ["muse", "Muse", "muse login"],
  ["pi", "Pi", "pi-acp --terminal-login"],
  ["prime", "Prime Intellect", "prime-agent"],
] as const) {
  test(`signed-out ${id} with empty health login string and checking=true shows Log In, never Checking or Refresh`, async () => {
    const entry: Entry = { id, name, models: [], checking: true };
    const { logins, open } = await mountPicker({
      entries: [claude, entry],
      signedOut: { [id]: "" },
      signIn: { harnessAuth: { [id]: "signedOut" } },
      catalogRefreshStatus: "fetching",
    });
    const popup = await open(name);
    expect(popup.textContent).not.toContain("Checking");
    expect(popup.textContent).not.toContain("Refreshing models");
    expect(popup.textContent).not.toContain("Refresh models");
    expect(popup.textContent).not.toContain("No models yet");
    expect(popup.textContent).not.toContain("Unavailable");
    const logIn = action(popup, /^Log In$/);
    expect(logIn, `${id} Log In row`).toBeDefined();
    await act(async () => logIn!.click());
    expect(logins).toEqual([[id, expectedLogin]]);
  });
}

test("signed-out OpenRouter with checking=true shows Connect OpenRouter, never Checking or Refresh", async () => {
  let added = 0;
  const entry: Entry = { id: "openrouter", name: "OpenRouter", models: [], checking: true };
  for (const full of [false, true]) {
    const { open } = await mountPicker({
      entries: [claude, entry],
      full,
      signedOut: { openrouter: "" },
      signIn: { harnessAuth: { openrouter: "signedOut" } },
      onAddAgent: () => {
        added += 1;
      },
    });
    const popup = await open("OpenRouter");
    expect(popup.textContent).not.toContain("Checking");
    expect(popup.textContent).not.toContain("Refresh models");
    const connect = action(popup, /^Connect OpenRouter$/);
    expect(connect).toBeDefined();
    await act(async () => connect!.click());
    act(() => root?.unmount());
    root = undefined;
    host.replaceChildren();
    for (const p of dom.window.document.querySelectorAll(".acpmux-quick-menu, .acpmux-cols, .acpmux-mp")) p.remove();
  }
  expect(added).toBe(2);
});

test("model chip immediately shows Sign In when active harness has signInRefusal or signedOut even while authPending", async () => {
  const kiro: Entry = {
    id: "kiro",
    name: "Kiro",
    models: [],
    unavailable: "Authentication required",
    probeFailed: true,
    signInRefusal: true,
  };
  const { chip } = await mountPicker({
    entries: [kiro],
    harness: "kiro",
    signIn: { harnessAuth: { kiro: "signedOut" }, authPending: true },
  });
  expect(chip().querySelector("[data-auth-warn]")?.textContent).toBe("Sign In");
});

test("model chip does not show Sign In for an uninstalled harness", async () => {
  const kiro: Entry = {
    id: "kiro",
    name: "Kiro",
    models: [],
    notInstalled: true,
  };
  const { chip } = await mountPicker({
    entries: [kiro],
    harness: "kiro",
    signedOut: { kiro: "kiro-cli login" },
    signIn: { harnessAuth: { kiro: "signedOut" } },
  });
  expect(chip().querySelector("[data-auth-warn]")?.textContent).toBeUndefined();
});

test("QuickModelColumns replaces Checking/Refresh with Signed out + Log In when target auth check resolves signedOut", async () => {
  const kiro: Entry = {
    id: "kiro",
    name: "Kiro",
    models: [],
    checking: true,
  };
  const { logins, open } = await mountPicker({
    entries: [claude, kiro],
    signIn: {
      harnessAuth: { kiro: "unknown" },
      readSessionAuth: async () => ({
        state: "signedOut",
        source: "authCheck",
        evidenceAt: 1,
        harness: "kiro",
        host: null,
        login: { kind: "terminal", command: "kiro-cli login", host: null },
      }),
    },
  });
  const popup = await open("Kiro");
  await settle();
  expect(popup.textContent).not.toContain("Checking");
  expect(popup.textContent).not.toContain("Refresh models");
  expect(popup.textContent).toContain("Sign in to use Kiro models");
  const logIn = action(popup, /^Log In$/);
  expect(logIn).toBeDefined();
  await act(async () => logIn!.click());
  expect(logins).toEqual([["kiro", "kiro-cli login"]]);
});

test("genuinely checking signed-in harness still shows Checking and Refresh models and does not mark footer unsigned", async () => {
  const kiro: Entry = {
    id: "kiro",
    name: "Kiro",
    models: [],
    checking: true,
  };
  const { open } = await mountPicker({
    entries: [claude, kiro],
    signIn: { harnessAuth: { kiro: "signedIn" } },
  });
  const popup = await open("Kiro");
  expect(popup.textContent).toContain("Checking");
  expect(action(popup, /^Refresh models$/)).toBeDefined();
  const foot = popup.querySelector<HTMLElement>(".acpmux-cols-profile-foot");
  expect(foot?.hasAttribute("data-unsigned")).toBe(false);
  expect(foot?.textContent).not.toContain("Checking");
});

test("uninstalled harness shows Not installed and Install even if signedOut contains its id", async () => {
  const kiro: Entry = {
    id: "kiro",
    name: "Kiro",
    models: [],
    notInstalled: true,
  };
  const { open } = await mountPicker({
    entries: [claude, kiro],
    signedOut: { kiro: "kiro-cli login" },
    signIn: { harnessAuth: { kiro: "signedOut" } },
    onAddAgent: () => undefined,
  });
  const popup = await open("Kiro");
  expect(popup.textContent).toContain("Not installed");
  expect(action(popup, /Install/)).toBeDefined();
  expect(action(popup, /^Log In$/)).toBeUndefined();
});

/// Opens the menu and clicks the rail tab whose name starts with `name` ("Factory Droid (droid)").
async function openTab(open: () => Promise<HTMLElement>, name: string): Promise<HTMLElement> {
  const popup = await open();
  const tab = [...popup.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].find((b) =>
    (b.getAttribute("aria-label") ?? "").startsWith(name),
  );
  expect(tab, `${name}'s tab`).toBeDefined();
  await act(async () => tab!.click());
  await settle();
  return dom.window.document.querySelector<HTMLElement>(".acpmux-cols") ?? popup;
}

// A harness that lists no model and that nothing says is signed in (Muse Code, Factory Droid, any
// ACP Registry agent) waits on its sign-in: its tab says so and offers Log In, and its account
// footer names no "CLI login" no one signed in to. acpmux's placeholder ("default") is no model.
const placeholder = [{ id: "default", name: "default (agent's choice)" }];
for (const [id, name, login, auth] of [
  ["muse", "Muse Code", "muse login", "unknown"],
  ["factory-droid", "Factory Droid", "droid", "unknown"],
  ["acme-agent", "Acme Agent", "cmux harness login acme-agent", "unknown"],
] as const) {
  test(`${id} with no models and ${auth} health shows a sign-in prompt, never No models yet or CLI login`, async () => {
    const entry: Entry = { id, name, family: id, kind: "acp", models: placeholder };
    const { logins, open } = await mountPicker({
      entries: [claude, entry],
      signIn: { harnessAuth: { [id]: auth } },
    });
    const popup = await openTab(open, name);
    expect(popup.textContent).toContain(`Sign in to use ${name}`);
    expect(popup.textContent).not.toContain("No models yet");
    const foot = popup.querySelector<HTMLElement>(".acpmux-cols-profile-foot");
    expect(foot?.textContent).not.toContain("CLI login");
    const logIn = action(popup, /^Log In$/);
    expect(logIn, `${id} Log In row`).toBeDefined();
    await act(async () => logIn!.click());
    expect(logins).toEqual([[id, login]]);
  });
}

test("a signed-in harness that lists no models still says No models yet, with no Log In", async () => {
  const muse: Entry = { id: "muse", name: "Muse Code", family: "muse", kind: "acp", models: placeholder };
  const { open } = await mountPicker({ entries: [claude, muse], signIn: { harnessAuth: { muse: "signedIn" } } });
  const popup = await open("Muse Code");
  expect(popup.textContent).toContain("No models yet");
  expect(popup.textContent).not.toContain("Sign in to use");
  expect(action(popup, /^Log In$/)).toBeUndefined();
});

// 2026-12-16: Antigravity's check answered no model while `agy` waited on macOS for its keychain,
// and the tab read "No models yet" with nothing to press. A checked harness with no model offers
// Refresh models, which checks it again.
test("a signed-in harness whose check answered no model offers Refresh models beside No models yet", async () => {
  const agy: Entry = { id: "antigravity", name: "Antigravity", family: "antigravity", kind: "acp", models: [] };
  const { open } = await mountPicker({ entries: [claude, agy], signIn: { harnessAuth: { antigravity: "signedIn" } } });
  const popup = await openTab(open, "Antigravity");
  expect(popup.textContent).toContain("No models yet");
  expect(action(popup, /^Refresh models$/)).toBeDefined();
  expect(action(popup, /^Log In$/)).toBeUndefined();
});

// 2026-12-16: Antigravity's model check waited 7 min in acpmux's background queue. Showing a tab
// with no model while its check is pending asks for it at once, through Refresh models (a person's
// ask): once per opening, never for a tab that lists models or one that is not shown.
test("showing an empty tab whose check is pending asks for its models once per opening", async () => {
  let asked = 0;
  const kiro: Entry = { id: "kiro", name: "Kiro", models: [], checking: true };
  const { open, chip } = await mountPicker({
    entries: [claude, kiro],
    signIn: { harnessAuth: { kiro: "signedIn" } },
    onRefresh: () => void (asked += 1),
  });
  // Opens on Claude Code, which lists models: nothing is asked.
  let popup = await open();
  expect(asked).toBe(0);
  popup = await openTab(async () => popup, "Kiro");
  expect(asked).toBe(1);
  // Away and back in one opening: no second ask.
  await openTab(async () => popup, "Claude");
  await openTab(async () => popup, "Kiro");
  expect(asked).toBe(1);
  // Closed, then opened again (on the chat's tab) and Kiro shown: one more.
  await act(async () => chip().click());
  await settle();
  expect(dom.window.document.querySelector(".acpmux-cols")).toBeNull();
  popup = await open();
  expect(asked).toBe(1);
  await openTab(async () => popup, "Kiro");
  expect(asked).toBe(2);
});

test("a tab that lists models, or offers Log In, asks for no models on show", async () => {
  let asked = 0;
  const kiro: Entry = { id: "kiro", name: "Kiro", models: [], checking: true };
  const { open } = await mountPicker({
    entries: [claude, kiro],
    signIn: { harnessAuth: { kiro: "signedOut" } },
    onRefresh: () => void (asked += 1),
  });
  const popup = await open();
  await openTab(async () => popup, "Kiro");
  expect(action(popup, /^Log In$/)).toBeDefined();
  await openTab(async () => popup, "Claude");
  expect(asked).toBe(0);
});

test("a harness acpmux's health has not checked keeps No models yet: nothing says it is signed out", async () => {
  const muse: Entry = { id: "muse", name: "Muse Code", family: "muse", models: placeholder };
  const { open } = await mountPicker({ entries: [claude, muse], signIn: { harnessAuth: {} } });
  const popup = await openTab(open, "Muse Code");
  expect(popup.textContent).toContain("No models yet");
  expect(popup.textContent).not.toContain("Sign in to use");
});

// "Checking…" hung for minutes on an agent that only a login could help: acpmux retries a probe
// that times out while the agent waits for its sign-in. A retrying probe with no sign-in reads as
// the sign-in; one for an agent health says is signed in still reads Checking.
test("a probe acpmux is retrying for an agent with no sign-in shows the sign-in, never Checking", async () => {
  const muse: Entry = { id: "muse", name: "Muse Code", family: "muse", models: placeholder, checking: true };
  const { logins, open } = await mountPicker({ entries: [claude, muse], signIn: { harnessAuth: { muse: "unknown" } } });
  const popup = await openTab(open, "Muse Code");
  expect(popup.textContent).not.toContain("Checking");
  expect(popup.textContent).toContain("Sign in to use Muse Code models");
  const logIn = action(popup, /^Log In$/);
  expect(logIn).toBeDefined();
  await act(async () => logIn!.click());
  expect(logins).toEqual([["muse", "muse login"]]);
});

test("a probe acpmux is retrying for a signed-in agent still says Checking", async () => {
  const muse: Entry = { id: "muse", name: "Muse Code", family: "muse", models: placeholder, checking: true };
  const { open } = await mountPicker({ entries: [claude, muse], signIn: { harnessAuth: { muse: "signedIn" } } });
  const popup = await openTab(open, "Muse Code");
  expect(popup.textContent).toContain("Checking");
  expect(popup.textContent).not.toContain("Sign in to use");
});

test("a harness that lists its models shows them, whatever its health says", async () => {
  const muse: Entry = {
    id: "muse",
    name: "Muse Code",
    family: "muse",
    kind: "acp",
    models: [{ id: "muse-large", name: "Muse Large" }],
  };
  const { open } = await mountPicker({ entries: [claude, muse], signIn: { harnessAuth: { muse: "unknown" } } });
  const popup = await open("Muse Code");
  expect(popup.textContent).toContain("Muse Large");
  expect(popup.textContent).not.toContain("Sign in to use");
});

// Clicking Factory Droid's rail tab (a branded id with a suffix, so a launch tab) closed the menu and
// started a chat on an agent that was not signed in. It stays open on the sign-in.
test("a launch tab whose harness waits on a sign-in keeps the menu open on its Log In", async () => {
  const droid: Entry = {
    id: "factory-droid",
    name: "Factory Droid",
    family: "factory-droid",
    kind: "acp",
    models: placeholder,
  };
  const { logins, open } = await mountPicker({
    entries: [claude, droid],
    signIn: { harnessAuth: { "factory-droid": "unknown" } },
  });
  await openTab(open, "Factory Droid");
  const popup = dom.window.document.querySelector<HTMLElement>(".acpmux-cols");
  expect(popup, "the menu stays open").not.toBeNull();
  expect(popup!.textContent).toContain("Sign in to use Factory Droid");
  const logIn = action(popup!, /^Log In$/);
  expect(logIn).toBeDefined();
  await act(async () => logIn!.click());
  expect(logins).toEqual([["factory-droid", "droid"]]);
});

// Qwen Code (the ACP Registry's `qwen-code`) closed the menu the same way: a registry agent's id reads
// as a brand and a word, but it is a harness of its own family, never a launch setup of another's.
test("Qwen Code signed out shows its sign-in in place, and its tab keeps the menu open", async () => {
  const qwen: Entry = { id: "qwen-code", name: "Qwen Code", family: "qwen-code", kind: "acp", models: placeholder };
  const started: string[] = [];
  const { logins, open } = await mountPicker({
    entries: [claude, qwen],
    signIn: { harnessAuth: { "qwen-code": "signedOut" } },
    onHarness: (id) => void started.push(id),
  });
  const popup = await openTab(open, "Qwen");
  expect(dom.window.document.querySelector(".acpmux-cols"), "the menu stays open").not.toBeNull();
  expect(started).toEqual([]);
  expect(popup.textContent).toContain("Sign in to use Qwen");
  const logIn = action(popup, /^Log In$/);
  expect(logIn).toBeDefined();
  await act(async () => logIn!.click());
  expect(logins).toEqual([["qwen-code", "cmux harness login qwen-code"]]);
});

test("a signed-in registry agent with no models shows its tab on a click, never starting a chat", async () => {
  const qwen: Entry = { id: "qwen-code", name: "Qwen Code", family: "qwen-code", kind: "acp", models: placeholder };
  const started: string[] = [];
  const { open } = await mountPicker({
    entries: [claude, qwen],
    signIn: { harnessAuth: { "qwen-code": "signedIn" } },
    onHarness: (id) => void started.push(id),
  });
  const popup = await openTab(open, "Qwen");
  expect(dom.window.document.querySelector(".acpmux-cols"), "the menu stays open").not.toBeNull();
  expect(started).toEqual([]);
  expect(popup.textContent).toContain("No models yet");
});

test("a launch setup of another harness's family still starts on a click", async () => {
  const acp: Entry = { id: "codex-acp", name: "Codex", family: "codex", kind: "acp", models: placeholder };
  const started: string[] = [];
  const { open } = await mountPicker({
    entries: [claude, acp],
    signIn: { harnessAuth: { "codex-acp": "signedIn" } },
    onHarness: (id) => void started.push(id),
  });
  const popup = await open();
  const names = [...popup.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].map((b) =>
    b.getAttribute("aria-label"),
  );
  const tab = [...popup.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].find(
    (b) => b.getAttribute("aria-label") !== "Claude Code",
  );
  expect(tab, `a second tab among ${names.join(", ")}`).toBeDefined();
  await act(async () => tab!.click());
  await settle();
  expect(started).toEqual(["codex-acp"]);
});

test("signed-out muse-code asks to sign in with Log In, and empty unproven muse-code never claims CLI login", async () => {
  const muse: Entry = {
    id: "muse-code",
    name: "Muse",
    mark: "muse",
    models: [],
    pickable: true,
  };
  const { logins, open } = await mountPicker({
    entries: [claude, muse],
    signIn: { harnessAuth: { "muse-code": "signedOut" } },
  });
  const popup = await open("Muse");
  expect(popup.textContent).toContain("Sign in to use Muse models");
  expect(popup.textContent).not.toContain("No models yet");
  const btn = action(popup, /^Log In$/);
  expect(btn).toBeDefined();
  const foot = popup.querySelector<HTMLElement>(".acpmux-cols-profile-foot");
  expect(foot?.textContent).not.toContain("CLI login");
  await act(async () => btn!.click());
  expect(logins).toEqual([["muse-code", "muse login"]]);
});

// cmux#85664: the Antigravity tab read "Sign in to use Antigravity models" with Log In above a
// footer naming its signed-in account. A family with a signed-in account (an added route or the
// CLI's own login, from `_acpmux/route/list`) never asks to log in, whatever its health check says.
for (const [label, health, signedOut] of [
  ["unknown health (keychain-only login)", "unknown", undefined],
  ["a built-in CLI home found signed out", "signedOut", { antigravity: "agy login" }],
] as const) {
  test(`a signed-in Antigravity account with ${label} shows no Log In`, async () => {
    const agy: Entry = { id: "antigravity", name: "Antigravity", family: "antigravity", kind: "acp", models: [] };
    const { open } = await mountPicker({
      entries: [claude, agy],
      ...(signedOut ? { signedOut } : {}),
      signIn: { harnessAuth: { antigravity: health }, signedInFamilies: new Set(["antigravity"]) },
    });
    const popup = await openTab(open, "Antigravity");
    expect(popup.textContent).not.toContain("Sign in to use");
    expect(popup.textContent).not.toContain("Signed out");
    expect(action(popup, /^Log In$/)).toBeUndefined();
  });
}

test("with no signed-in account, an Antigravity tab with no models still asks to log in", async () => {
  const agy: Entry = { id: "antigravity", name: "Antigravity", family: "antigravity", kind: "acp", models: [] };
  const { open } = await mountPicker({
    entries: [claude, agy],
    signIn: { harnessAuth: { antigravity: "unknown" }, signedInFamilies: new Set(["claude"]) },
  });
  const popup = await openTab(open, "Antigravity");
  expect(action(popup, /^Log In$/)).toBeDefined();
});

// cmux#85664: while its first models load, the tab read "Refreshing models" above "No models yet".
test("a tab whose models are refreshing shows a loading row, never No models yet", async () => {
  const agy: Entry = { id: "antigravity", name: "Antigravity", family: "antigravity", kind: "acp", models: [] };
  const { open } = await mountPicker({
    entries: [claude, agy],
    catalogRefreshStatus: "fetching",
    signIn: { harnessAuth: { antigravity: "signedIn" } },
  });
  const popup = await openTab(open, "Antigravity");
  expect(popup.querySelector("[data-loading-models]")?.textContent).toContain("Loading models");
  expect(popup.textContent).not.toContain("No models yet");
  expect(action(popup, /^Refreshing models$/)).toBeUndefined();
  expect(action(popup, /^Log In$/)).toBeUndefined();
});
