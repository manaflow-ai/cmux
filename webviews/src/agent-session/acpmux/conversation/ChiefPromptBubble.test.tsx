// l10n-allow-file: test fixture prompts, not shipped UI.
// A prompt the Chief sent a subagent says so, and a long task opens on its first lines with Show
// all (Lawrence 2026-10-19: every prompt shows, attributed, long Chief tasks collapsed).
import { afterEach, expect, test } from "bun:test";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ChiefPromptBubble } from "./ChiefPromptBubble";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function render(text: string, actions?: React.ReactNode): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const host = dom.window.document.getElementById("root")!;
  act(() => {
    root = createRoot(host);
    root.render(<ChiefPromptBubble text={text} actions={actions} />);
  });
  return host;
}

afterEach(async () => {
  act(() => root?.unmount());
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

test("a short Chief prompt shows whole, marked as sent from the Chief", () => {
  const host = render("Fix the prompt bubble");
  expect(host.querySelector(".cv-user__from")?.textContent).toBe("Sent from Chief");
  expect(host.querySelector(".cv-user__bubble")?.textContent).toBe("Fix the prompt bubble");
  expect(host.querySelector(".cv-user__bubble--collapsed")).toBeNull();
  expect(host.querySelector(".cv-user__more")).toBeNull();
});

test("a long Chief task opens collapsed and Show more opens it", () => {
  const task = Array.from({ length: 20 }, (_, index) => `Step ${index + 1}: do the thing.`).join("\n");
  const host = render(task);
  const bubble = () => host.querySelector(".cv-user__bubble")!;
  const toggle = () => host.querySelector<HTMLButtonElement>(".cv-user__more")!;
  expect(bubble().classList.contains("cv-user__bubble--collapsed")).toBe(true);
  // The whole text stays in the bubble (select and copy take all of it); only its height is clamped.
  expect(bubble().querySelector(".cv-user__clamp")?.textContent).toBe(task);
  expect(toggle().textContent).toBe("Show more");
  expect(toggle().getAttribute("aria-expanded")).toBe("false");
  act(() => {
    toggle().dispatchEvent(new dom!.window.MouseEvent("click", { bubbles: true }));
  });
  expect(bubble().classList.contains("cv-user__bubble--collapsed")).toBe(false);
  expect(toggle().textContent).toBe("Show less");
  expect(toggle().getAttribute("aria-expanded")).toBe("true");
});

// Lawrence and Lucas, 2026-11-11 standup: Show all under the bubble was ugly; it goes inside the
// bubble, as its whole bottom row, as a long prompt's Show more does. The action row stays under it.
test("Show all is the bubble's own bottom row; the action row stays under the bubble", () => {
  const task = Array.from({ length: 20 }, (_, index) => `Step ${index + 1}.`).join("\n");
  const host = render(task, <div className="cv-user__actions">actions</div>);
  const toggle = host.querySelector<HTMLButtonElement>(".cv-user__more")!;
  const bubble = host.querySelector<HTMLElement>(".cv-user__bubble")!;
  expect(toggle.parentElement).toBe(bubble);
  expect(bubble.lastElementChild).toBe(toggle);
  expect(bubble.nextElementSibling?.classList.contains("cv-user__actions")).toBe(true);
  // A short prompt has no toggle, and its action row stays where it was.
  act(() => root?.render(<ChiefPromptBubble text="Short" actions={<div className="cv-user__actions">a</div>} />));
  expect(host.querySelector(".cv-user__more")).toBeNull();
  expect(host.querySelector(".cv-user__actions")).not.toBeNull();
});

// Leo 2026-10-31: the collapsed bubble showed half of the next line under its last one. The clamp
// is on an inner box, so the bubble's bottom padding never shows clipped text.
test("a collapsed task clamps an inner box, inside the bubble's padding", () => {
  const task = Array.from({ length: 20 }, (_, index) => `Step ${index + 1}.`).join("\n");
  const host = render(task);
  const clamp = host.querySelector(".cv-user__bubble--collapsed > .cv-user__clamp");
  expect(clamp?.textContent).toBe(task);
});

test("a Chief prompt with Markdown renders blockquotes and inline code instead of raw syntax", () => {
  const host = render("> Quoted context\n\nFix `PromptText.tsx` next.");
  const quote = host.querySelector(".cv-user__bubble .cv-user__markdown .cv-quote");
  expect(quote?.textContent).toContain("Quoted context");
  expect(host.querySelector(".cv-user__bubble")?.textContent).not.toContain("> Quoted");
  expect(host.querySelector(".cv-user__bubble .cv-code")?.textContent).toBe("PromptText.tsx");
});
