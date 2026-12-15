import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { ModelPickerProps } from "../src/agent-session/acpmux/modelPickerLayout";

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
  for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu, .acpmux-cols")) popup.remove();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

// The person, 2026-12-14: "sometimes it says checking for models but the problem is that the user
// isn't logged in.. it should instead say log in ... this happens for copilot, openrouter, kiro,
// oh-my-pi etc." and oh-my-pi's tab read "No models yet" with nothing to press. A harness with a
// login that is not known signed in and lists no model reads Signed out with its Log In, in both
// pickers, whatever state its probe is in: never Checking…, No models yet, Refresh models or
// Unavailable. Health that reads signed in keeps the probe's own state.
type Entry = ModelPickerProps["catalog"][number];
const claude = {
  id: "claude",
  name: "Claude Code",
  models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }],
} as Entry;

/// Every harness whose sign-in is a terminal login, with that login (localAccountSignIn.ts).
const LOGINS: readonly (readonly [id: string, login: string])[] = [
  ["antigravity", "agy acp --login"],
  ["grok", "grok login --device-auth"],
  ["gemini", "gemini"],
  ["pi", "pi-acp --terminal-login"],
  ["opencode", "opencode auth login"],
  ["github-copilot", "opencode auth login --provider github-copilot"],
  ["copilot", "cmux harness login copilot"],
  ["openrouter", "cmux openrouter login"],
  ["cursor", "cursor-agent login"],
  ["kiro", "kiro-cli login"],
  ["openclaw", "openclaw onboard"],
  ["hermes", "hermes model"],
  ["omp", "omp login"],
  ["muse", "muse login"],
  ["deepseek", "dsh web"],
  ["prime", "prime-agent"],
];

type Shape = {
  name: string;
  entry: Partial<Entry>;
  health?: "signedOut";
};
const SHAPES: readonly Shape[] = [
  { name: "health reads signed out", entry: {}, health: "signedOut" },
  { name: "its probe finished with no model and health unknown", entry: {} },
  {
    name: "a probe refused for its sign-in",
    entry: {
      unavailable: "Authentication required (code -32000)",
      probeFailed: true,
      refusalConfirmed: true,
      signInRefusal: true,
    } as Partial<Entry>,
  },
  {
    name: "its probe still checking while health reads signed out",
    entry: { checking: true } as Partial<Entry>,
    health: "signedOut",
  },
  {
    name: "a probe timeout while health reads signed out",
    entry: {
      unavailable: "the model probe timed out after 60 s",
      probeFailed: true,
    } as Partial<Entry>,
    health: "signedOut",
  },
];

async function openOn(
  entries: Entry[],
  tabName: string,
  full: boolean,
  signedOut?: Record<string, string>,
  harnessAuth?: Record<string, "signedIn">,
) {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const { SignInContext } = await import("../src/agent-session/acpmux/signIn");
  const logins: [string, string][] = [];
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <SignInContext.Provider value={harnessAuth ? { signedOut: {}, harnessAuth, logIn: () => undefined } : undefined}>
        <ModelPicker
          catalog={entries}
          harness="claude"
          label="Model"
          efforts={[]}
          recents={[]}
          quick={full ? undefined : {}}
          onLand={() => undefined}
          onEffort={() => undefined}
          onHarness={() => undefined}
          onLogIn={(harness, login) => void logins.push([harness, login])}
          {...(signedOut ? { signedOut } : {})}
          catalogRefresh={{ status: "idle", refresh: () => undefined }}
        />
      </SignInContext.Provider>,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  const doc = dom.window.document;
  const tab = full
    ? [...doc.querySelectorAll<HTMLElement>(".acpmux-mp button")].find((b) =>
        (b.getAttribute("aria-label") ?? b.title ?? "").startsWith(tabName),
      )
    : [...doc.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].find((b) =>
        (b.getAttribute("aria-label") ?? "").startsWith(tabName),
      );
  if (!tab) {
    const labels = [...doc.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"], .acpmux-mp button')]
      .map((b) => b.getAttribute("aria-label") ?? b.title)
      .filter(Boolean);
    return { logins, popup: undefined, labels };
  }
  await act(async () => tab.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  return {
    logins,
    popup: doc.querySelector<HTMLElement>(".acpmux-cols, .acpmux-mp")!,
  };
}

const action = (popup: HTMLElement, label: RegExp) =>
  [...popup.querySelectorAll<HTMLElement>('button, [role="button"], [role="menuitem"]')].find((row) =>
    label.test((row.querySelector(".acpmux-cols-name, .acpmux-menu-label")?.textContent ?? row.textContent) || ""),
  );

for (const [form, full] of [
  ["column", false],
  ["full", true],
] as const)
  for (const shape of SHAPES)
    test(`the ${form} picker offers every harness's own login when ${shape.name}`, async () => {
      const { agentName } = await import("../src/agent-session/acpmux/agents");
      const misses: string[] = [];
      for (const [id, login] of LOGINS) {
        const name = id === "github-copilot" ? "GitHub Copilot (OpenCode)" : agentName(id, id);
        const entry = { id, name, models: [], ...shape.entry } as Entry;
        const { logins, popup, labels } = await openOn(
          [claude, entry],
          name,
          full,
          shape.health ? { [id]: login } : undefined,
        );
        if (!popup) {
          misses.push(`${id}: no tab named ${name} in ${JSON.stringify(labels)}`);
          act(() => root?.unmount());
          root = undefined;
          continue;
        }
        const text = popup.textContent ?? "";
        const stale = ["Checking", "No models yet", "Refresh models", "Refreshing models", "Unavailable"].filter(
          (word) => text.includes(word),
        );
        const logIn = action(popup, /^Log In$/);
        if (logIn) await act(async () => logIn.click());
        if (stale.length || !logIn || JSON.stringify(logins) !== JSON.stringify([[id, login]]))
          misses.push(`${id}: ${logIn ? "" : "no Log In; "}${stale.join(", ")} ${JSON.stringify(logins)}`);
        act(() => root?.unmount());
        root = undefined;
        host.replaceChildren();
        for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu, .acpmux-cols, .acpmux-mp"))
          popup.remove();
      }
      expect(misses).toEqual([]);
    });

// No evidence of a sign-in owed keeps the probe's own state: a probe still running reads its bounded
// Checking…, a timed-out one Unavailable with Refresh models. A lazily listed or unprobed catalog
// harness never reads signed out for having no model yet.
for (const [shape, entry, word] of [
  ["still checking", { checking: true }, "Checking"],
  ["timed out", { unavailable: "the model probe timed out after 60 s", probeFailed: true }, "Unavailable"],
] as const)
  test(`a harness whose probe ${shape} with health unknown keeps ${word}, never Log In`, async () => {
    const kiro = { id: "kiro", name: "Kiro", models: [], ...entry } as Entry;
    const { popup } = await openOn([claude, kiro], "Kiro", false);
    expect(popup).toBeDefined();
    expect(popup!.textContent).toContain(word);
    expect(action(popup!, /^Log In$/)).toBeUndefined();
  });

// Health that reads signed in keeps a failed probe's own state: a timeout is no sign-in there.
test("a signed-in harness whose probe timed out stays Unavailable with Refresh models", async () => {
  const omp = {
    id: "omp",
    name: "Omp",
    models: [],
    unavailable: "the model probe timed out after 60 s",
    probeFailed: true,
  } as Entry;
  const { popup } = await openOn([claude, omp], "Omp", false, undefined, {
    omp: "signedIn",
  });
  expect(popup!.textContent).toContain("Unavailable");
  expect(action(popup!, /^Log In$/)).toBeUndefined();
});

// The person, 2026-12-14: `opencode auth login --provider github-copilot` said "Login successful"
// and the picker still read GitHub Copilot (OpenCode) Signed out with Log In, a loop no login ends.
// Their Copilot Free plan marks none of its models for OpenCode's picker (Copilot's /models
// `model_picker_enabled`), so OpenCode drops the provider. Signed in with no Copilot model reads
// as the plan's limit, and offers the native GitHub Copilot CLI instead of a login: its own tab in
// the full picker, its route of the Copilot tab in the column picker (here not installed).
for (const [form, full] of [
  ["column", false],
  ["full", true],
] as const)
  test(`the ${form} picker reads a signed-in Copilot with no OpenCode model as its plan's, not signed out`, async () => {
    const viaOpenCode = { id: "github-copilot", name: "GitHub Copilot (OpenCode)", models: [], top: [] } as Entry;
    const copilotCli = {
      id: "github-copilot-cli",
      name: "GitHub Copilot CLI",
      models: [{ id: "gpt-5-mini", name: "GPT-5 mini" }],
      notInstalled: true,
    } as Entry;
    const { popup, logins, labels } = await openOn(
      [claude, viaOpenCode, copilotCli],
      full ? "GitHub Copilot (OpenCode)" : "GitHub Copilot",
      full,
      undefined,
      { "github-copilot": "signedIn" },
    );
    expect(labels ?? []).toEqual([]);
    const text = popup!.textContent ?? "";
    expect(text).toContain("Your Copilot plan offers no models in OpenCode");
    expect(text).not.toContain("Signed out");
    expect(text).not.toContain("isn't signed in");
    expect(action(popup!, /^Log In$/)).toBeUndefined();
    const useCli = action(popup!, /^Use GitHub Copilot CLI$/);
    expect(useCli).toBeDefined();
    await act(async () => useCli!.click());
    await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
    expect(logins).toEqual([]);
    const after = dom.window.document.querySelector<HTMLElement>(".acpmux-cols, .acpmux-mp");
    expect(after?.textContent ?? "").not.toContain("Your Copilot plan offers no models in OpenCode");
    // The CLI's route now shows: not installed here, so it reads so (with Install where the composer can).
    expect(after?.textContent ?? "").toMatch(/not installed/i);
  });
