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
}: {
  entries: Entry[];
  harness?: string;
  full?: boolean;
  signedOut?: Readonly<Record<string, string>>;
  signIn?: Partial<SignIn>;
  catalogRefreshStatus?: "idle" | "fetching" | "updated" | "error";
  onAddAgent?: () => void;
  sessionAuth?: ModelPickerProps["sessionAuth"];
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
      onHarness={() => undefined}
      onLogIn={(h, cmd) => void logins.push([h, cmd])}
      {...(onAddAgent ? { onAddAgent } : {})}
      {...(signedOut ? { signedOut } : {})}
      {...(sessionAuth ? { sessionAuth } : {})}
      catalogRefresh={{ status: catalogRefreshStatus, refresh: () => undefined }}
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
  expect(popup.textContent).toContain("Signed out");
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

test("signed-out muse-code shows Signed out and Log In, and empty unproven muse-code never claims CLI login", async () => {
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
  expect(popup.textContent).toContain("Signed out");
  expect(popup.textContent).not.toContain("No models yet");
  const btn = action(popup, /^Log In$/);
  expect(btn).toBeDefined();
  const foot = popup.querySelector<HTMLElement>(".acpmux-cols-profile-foot");
  expect(foot?.textContent).not.toContain("CLI login");
  await act(async () => btn!.click());
  expect(logins).toEqual([["muse-code", "muse login"]]);
});
