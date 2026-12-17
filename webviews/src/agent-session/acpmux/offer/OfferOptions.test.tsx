// l10n-allow-file: test fixtures.
// Verifies the Options popover's Model, Effort, and Permissions Select triggers use the shared
// closed-kit button class (`ui-btn`) styled by `ui/controls.css` (and render their chevron),
// rather than falling back to unthemed browser button chrome in the agent pane.
import { afterEach, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxSessionOffer } from "../model";
import { OfferOptionRows } from "./OfferOptions";
import type { OfferDefaults } from "./offerChoice";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "SVGElement",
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
    SVGElement: dom.window.SVGElement,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function render(node: ReactNode): Promise<HTMLElement> {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return container;
}

const OFFER: AcpmuxSessionOffer = {
  offerId: "offer-1",
  title: "Next speed wave",
  prompt: "Continue optimizing webviews hot paths.",
  cwd: "/Users/leoli/Projects/cmux",
  worktree: false,
};

const DEFAULTS: OfferDefaults = {
  harness: "antigravity",
  models: [
    { value: "gemini-4-neon", name: "Gemini 4 Neon" },
    { value: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen" },
  ],
  effort: {
    configId: "effort",
    options: [
      { value: "low", name: "Low" },
      { value: "high", name: "High" },
    ],
  },
  modes: [
    { value: "default", name: "Ask before edits" },
    { value: "bypassPermissions", name: "Bypass permissions" },
  ],
};

test("Model, Effort, and Permissions Select triggers carry ui-btn and chevron for controls.css theming", async () => {
  const container = await render(
    <OfferOptionRows
      offer={OFFER}
      defaults={DEFAULTS}
      choice={{ worktree: false }}
      onChoice={() => undefined}
      onPick={() => undefined}
      onDismiss={() => undefined}
    />,
  );
  const triggers = [...container.querySelectorAll<HTMLButtonElement>("button.ui-select-button")];
  expect(triggers.length).toBe(3);
  for (const button of triggers) {
    expect(button.classList.contains("ui-button")).toBe(true);
    expect(button.classList.contains("ui-btn")).toBe(true);
    expect(button.classList.contains("acpmux-task-option-select")).toBe(true);
    expect(button.querySelector(".ui-select-value")).not.toBeNull();
    expect(button.querySelector(".ui-select-chevron")).not.toBeNull();
  }
});

test("suggestedTasks.css overrides the ui-btn select trigger using design tokens", () => {
  const css = fs.readFileSync(path.join(import.meta.dir, "suggestedTasks.css"), "utf8");
  expect(css).toContain(".ui-button.ui-btn.ui-select-button.acpmux-task-option-select");
});
