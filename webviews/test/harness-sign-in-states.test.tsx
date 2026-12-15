import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { ModelPickerProps } from "../src/agent-session/acpmux/modelPickerLayout";
import { SignInContext, type SignIn } from "../src/agent-session/acpmux/signIn";
import { INSTALL_COMMANDS } from "../src/agent-session/acpmux/harnesses/harnessRows";
import { loginFor } from "../src/agent-session/acpmux/localAccountSignIn";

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

// The person, 2026-12-14: "sometimes it says checking for models / No models yet when the user
// isn't logged in or just signed in — it should show Log In". oh-my-pi's tab read "No models yet"
// (its footer already named "Omp CLI login"); Copilot, OpenRouter and Kiro did the same. A harness
// with a login that lists no model and is not known signed in owes a sign-in: every picker shows
// Signed out and its Log In, running that harness's own login, never No models yet, Checking or
// Unavailable with Refresh models.
type Entry = ModelPickerProps["catalog"][number];
type Auth = NonNullable<SignIn["harnessAuth"]>[string];
const claude = { id: "claude", name: "Claude Code", models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }] } as Entry;

async function openOn(entries: Entry[], tabName: string, full: boolean, sign: Partial<SignIn> = {}) {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const logins: [string, string][] = [];
  root = createRoot(host);
  const ctx = { signedOut: {}, ...sign } as SignIn;
  await act(async () =>
    root!.render(
      <SignInContext.Provider value={ctx}>
        <ModelPicker
          catalog={entries}
          harness="claude"
          label="Model"
          efforts={[]}
          recents={[]}
          quick={full ? undefined : {}}
          {...(sign.signedOut ? { signedOut: sign.signedOut } : {})}
          onLand={() => undefined}
          onEffort={() => undefined}
          onHarness={() => undefined}
          onLogIn={(harness, login) => void logins.push([harness, login])}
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
    : [...doc.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].find(
        (b) => b.getAttribute("aria-label") === tabName,
      ) ??
      // Harnesses one company ships share its tab (Gemini under Antigravity's): the one tab that
      // is not Claude Code's is this harness's.
      [...doc.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].find(
        (b) => b.getAttribute("aria-label") !== "Claude Code",
      );
  expect(tab, `${tabName}'s tab`).toBeDefined();
  await act(async () => tab!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  return { logins, popup: doc.querySelector<HTMLElement>(".acpmux-cols, .acpmux-mp")! };
}

const action = (popup: HTMLElement, label: RegExp) =>
  [...popup.querySelectorAll<HTMLElement>('button, [role="button"], [role="menuitem"]')].find((row) =>
    label.test((row.querySelector(".acpmux-cols-name, .acpmux-menu-label")?.textContent ?? row.textContent) || ""),
  );

// Every harness cmux installs that names a terminal login (claude and codex sign in their own way).
const harnesses = Object.keys(INSTALL_COMMANDS)
  .map((id) => [id, loginFor([], [], id)] as const)
  .filter((pair): pair is readonly [string, string] => !!pair[1] && pair[0] !== "claude" && pair[0] !== "codex");

const shapes: [string, (id: string, login: string) => { entry: Partial<Entry>; sign: Partial<SignIn> }][] = [
  ["health reads signed out", (id, login) => ({ entry: {}, sign: { signedOut: { [id]: login } } })],
  ["health reads expired, still probing", (id, login) => ({ entry: { checking: true }, sign: { signedOut: { [id]: login } } })],
  ["health unknown and no model listed", (id) => ({ entry: {}, sign: { harnessAuth: { [id]: "unknown" as Auth } } })],
  ["no health read yet and no model listed", () => ({ entry: {}, sign: {} })],
  [
    "a probe refused for its sign-in",
    () => ({ entry: { unavailable: "Authentication required", probeFailed: true, signInRefusal: true }, sign: {} }),
  ],
];

test("the table covers the harnesses the person named", () => {
  const ids = harnesses.map(([id]) => id);
  for (const id of ["omp", "kiro", "github-copilot", "openrouter", "cursor"]) expect(ids).toContain(id);
});

for (const [form, full] of [
  ["column", false],
  ["full", true],
] as const)
  for (const [id, login] of harnesses)
    for (const [shape, make] of shapes)
      test(`the ${form} picker offers ${id}'s own login when ${shape}`, async () => {
        const { entry, sign } = make(id, login);
        const name = `H ${id}`;
        const harness = { id, name, models: [], login, ...entry } as unknown as Entry;
        const { logins, popup } = await openOn([claude, harness], name, full, sign);
        const text = popup.textContent ?? "";
        expect(text).not.toContain("No models yet");
        expect(text).not.toContain("Checking");
        expect(text).not.toContain("Refresh models");
        expect(text).not.toContain("Unavailable");
        const logIn = action(popup, /^Log In$/);
        expect(logIn, text).toBeDefined();
        await act(async () => logIn!.click());
        expect(logins).toEqual([[id, login]]);
      });

// A harness health reads signed in that lists nothing yet is not offered a login.
test("a signed-in harness with no model listed yet is not offered a login", async () => {
  const omp = { id: "omp", name: "H omp", models: [], login: "omp login" } as unknown as Entry;
  const { popup } = await openOn([claude, omp], "H omp", false, { harnessAuth: { omp: "signedIn" as Auth } });
  expect(action(popup, /^Log In$/)).toBeUndefined();
});
