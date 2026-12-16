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

// The person's Nightly, 2026-12-14: Cursor's tab read "Unavailable" with a Refresh models row
// (footer "Cursor Unavailable"), where only a sign-in could help. The picker offered a harness's
// login only when the refusal matched its own copy of a few words; acpmux already reads every
// sign-in refusal (`probeSignIn`, recovery::probe_wants_sign_in), so the tab offers Log In on that.
type Entry = ModelPickerProps["catalog"][number];
const claude = { id: "claude", name: "Claude Code", models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }] } as Entry;

async function openOn(entries: Entry[], tabName: string, full: boolean) {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const logins: [string, string][] = [];
  root = createRoot(host);
  await act(async () =>
    root!.render(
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
        catalogRefresh={{ status: "idle", refresh: () => undefined }}
      />,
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

for (const [form, full] of [
  ["column", false],
  ["full", true],
] as const)
  for (const reason of ["OAuth token has expired", "Not logged in · Please run /login", "authentication_failed"])
    test(`the ${form} picker offers Cursor's login for a sign-in refusal acpmux names: ${reason}`, async () => {
      const cursor = {
        id: "cursor",
        name: "Cursor",
        models: [{ id: "default", name: "default (agent's choice)" }],
        unavailable: reason,
        probeFailed: true,
        refusalConfirmed: true,
        signInRefusal: true,
      } as Entry;
      const { logins, popup } = await openOn([claude, cursor], "Cursor", full);
      expect(popup.textContent).not.toContain("Refresh models");
      expect(popup.textContent).not.toContain("Unavailable");
      const logIn = action(popup, /^Log In$/);
      expect(logIn, popup.textContent ?? "").toBeDefined();
      await act(async () => logIn!.click());
      expect(logins).toEqual([["cursor", "cursor-agent login"]]);
    });

// A failure no login clears (a timeout) stays Unavailable with Refresh models.
test("a probe timeout stays Unavailable with Refresh models, never a login", async () => {
  const cursor = {
    id: "cursor",
    name: "Cursor",
    models: [],
    unavailable: "the model probe timed out after 60 s",
    probeFailed: true,
  } as Entry;
  const { popup } = await openOn([claude, cursor], "Cursor", false);
  expect(popup.textContent).toContain("Unavailable");
  expect(action(popup, /^Log In$/)).toBeUndefined();
});

// acpmux's mark reaches the picker's entry through every catalog layer: its two lists, the picker
// catalog and the composer's entries.
test("acpmux's probeSignIn reaches the composer's picker entry", async () => {
  const { mergeModelCatalog } = await import("../src/agent-session/acpmux/modelCatalog");
  const { normalizeCatalog } = await import("../src/agent-session/acpmux/harnessCatalog");
  const { buildPickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
  const refusal = { probeError: "OAuth token has expired", probeErrorConfirmed: true, probeSignIn: true };
  const names = { harnesses: { cursor: { argv: ["cursor-agent", "acp"], family: "cursor", ...refusal } } };
  const probed = { harnesses: [{ harness: "cursor", kind: "acp", models: [{ id: "default" }], ...refusal }] };
  for (const catalog of [mergeModelCatalog(names, probed), normalizeCatalog(names)]) {
    expect(catalog.find((entry) => entry.id === "cursor")).toMatchObject({ signInRefusal: true });
    const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: catalog });
    const entry = composerPickerEntries({ catalog } as never, picker).find((candidate) => candidate.id === "cursor");
    expect(entry).toMatchObject({ unavailable: "OAuth token has expired", signInRefusal: true });
  }
});
