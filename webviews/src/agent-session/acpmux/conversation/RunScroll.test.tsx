// l10n-allow-file: test fixture text, not shipped UI.
// A long opened run scrolls in its own box of 14 lines, faded where more is hidden, as the
// Codex app draws it (Lucas, 2026-11-11; runScroll.experiment.ts). The `inline` arm draws every line
// in the transcript's one scroll, as before (Leo, #26696).
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { ANCHORED_COLLAPSE_EVENT } from "./foldAnchor";
import { RunScroll } from "./RunScroll";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "Node",
  "HTMLElement",
  "Element",
  "MutationObserver",
  "CustomEvent",
  "IS_REACT_ACT_ENVIRONMENT",
];

async function render(node?: React.ReactNode): Promise<HTMLElement> {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { pretendToBeVisual: true });
  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    MutationObserver: dom.window.MutationObserver,
    CustomEvent: dom.window.CustomEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const container = dom.window.document.getElementById("root")!;
  await act(async () => {
    root = createRoot(container);
    root.render(<RunScroll>{node ?? <p>calls</p>}</RunScroll>);
  });
  return container;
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
  delete scope.cmuxExperiments;
});

/// The box's sizes, as a 220px box over 500px of lines scrolled to `top`.
function place(box: HTMLElement, top: number) {
  Object.defineProperty(box, "scrollHeight", { configurable: true, value: 500 });
  Object.defineProperty(box, "clientHeight", { configurable: true, value: 220 });
  box.scrollTop = top;
  box.dispatchEvent(new dom!.window.Event("scroll"));
}

function rect(top: number, height: number): DOMRect {
  return {
    x: 0,
    y: top,
    top,
    bottom: top + height,
    left: 0,
    right: 400,
    width: 400,
    height,
    toJSON: () => ({}),
  } as DOMRect;
}

test("a long run fades only where more is hidden: under it at the top, over it at the end", async () => {
  const container = await render();
  const box = container.querySelector<HTMLElement>(".cv-run-scroll")!;
  expect(box.textContent).toBe("calls");
  await act(async () => place(box, 0));
  expect([box.hasAttribute("data-fade-top"), box.hasAttribute("data-fade-bottom")]).toEqual([false, true]);
  await act(async () => place(box, 100));
  expect([box.hasAttribute("data-fade-top"), box.hasAttribute("data-fade-bottom")]).toEqual([true, true]);
  await act(async () => place(box, 280));
  expect([box.hasAttribute("data-fade-top"), box.hasAttribute("data-fade-bottom")]).toEqual([true, false]);
});

test("the inline arm draws the lines with no box of their own", async () => {
  scope.cmuxExperiments = { "run-scroll": "inline" };
  const container = await render();
  expect(container.querySelector(".cv-run-scroll")).toBeNull();
  expect(container.textContent).toBe("calls");
});

test("expanding an inner step lifts the cap, holds through close exit fade, and restores the 224px cap once closed", async () => {
  let setPhase!: (phase: "closed" | "open" | "fading") => void;
  function StepFixture() {
    const [phase, update] = useState<"closed" | "open" | "fading">("closed");
    setPhase = update;
    return (
      <div className="cv-step">
        <button type="button" className="cv-tool is-toggle" aria-expanded={phase === "open"}>
          Run command
        </button>
        {phase !== "closed" && (
          <div className="cv-fold cv-anchored-collapse" data-open={phase === "open" ? "true" : "false"}>
            <pre>output</pre>
          </div>
        )}
        <button type="button" aria-haspopup="menu" aria-expanded="true">
          Menu
        </button>
      </div>
    );
  }
  const container = await render(<StepFixture />);
  const box = container.querySelector<HTMLElement>(".cv-run-scroll")!;
  // Collapsed run stays capped at 224px even when an unrelated menu trigger has aria-haspopup.
  expect(box.hasAttribute("data-has-open-child")).toBe(false);

  // Expanding a step sets data-has-open-child immediately.
  await act(async () => setPhase("open"));
  expect(box.hasAttribute("data-has-open-child")).toBe(true);

  // During the 40ms close exit-lead fade (aria-expanded=false, .cv-anchored-collapse still mounted),
  // the raised cap holds so height changes in one frame when the body unmounts (fold.ts rule 7).
  await act(async () => setPhase("fading"));
  expect(box.hasAttribute("data-has-open-child")).toBe(true);

  // Once the body unmounts, data-has-open-child clears and the compact 224px cap returns.
  await act(async () => setPhase("closed"));
  expect(box.hasAttribute("data-has-open-child")).toBe(false);

  // Verify conversation.css lifts max-height on both [data-has-open-child] and :has(...) with no height transition.
  const css = readFileSync(new URL("./conversation.css", import.meta.url), "utf8");
  const rule = css.match(/\.cv-run-scroll\[data-has-open-child\][^}]*\}/)?.[0] ?? "";
  expect(rule).toContain("max-height: min(70vh, 640px)");
  expect(rule).toContain(":has(");
  expect(rule).not.toMatch(/transition/i);
});

test("expanding a bottom step past even the raised cap scrolls its body into view, and collapsing restores the header into view", async () => {
  let setOpen!: (open: boolean) => void;
  function BottomStepFixture() {
    const [open, update] = useState(false);
    setOpen = update;
    return (
      <div className="cv-step" data-testid="bottom-step">
        <button type="button" className="cv-tool is-toggle" aria-expanded={open}>
          Bottom tool call
        </button>
        {open && (
          <div className="cv-fold cv-anchored-collapse" data-open="true">
            <pre>expanded output</pre>
          </div>
        )}
      </div>
    );
  }
  const container = await render(<BottomStepFixture />);
  const box = container.querySelector<HTMLElement>(".cv-run-scroll")!;
  const step = container.querySelector<HTMLElement>('[data-testid="bottom-step"]')!;
  const button = step.querySelector<HTMLButtonElement>("button")!;

  // Scenario A: box is already at raised 640px cap over 1200px of content; bottom visible step
  // sits at y=610..634 inside the box and expands a 180px body below the 640px bottom edge.
  let boxClientHeight = 640;
  let boxScrollHeight = 1200;
  let headerAbsTop = 810;
  let stepHeight = 204;
  Object.defineProperty(box, "clientHeight", { configurable: true, get: () => boxClientHeight });
  Object.defineProperty(box, "scrollHeight", { configurable: true, get: () => boxScrollHeight });
  box.scrollTop = 200;
  box.getBoundingClientRect = () => rect(0, boxClientHeight);
  button.getBoundingClientRect = () => rect(headerAbsTop - box.scrollTop, 24);
  step.getBoundingClientRect = () => rect(headerAbsTop - box.scrollTop, stepHeight);

  await act(async () => {
    button.dispatchEvent(new dom!.window.CustomEvent(ANCHORED_COLLAPSE_EVENT, { bubbles: true, detail: true }));
    setOpen(true);
  });
  // Body bottom = 810 + 204 = 1014; with 24px bottom fade clearance: 1014 + 24 - 640 = 398.
  expect(box.scrollTop).toBe(398);
  expect(box.hasAttribute("data-has-open-child")).toBe(true);

  // Scenario B: collapsing the last open step returns the box to 224px over 576px of content;
  // scrollTop had clamped to 98 while expanded, leaving the collapsed bottom header (at 552..576)
  // below the 224px box. RunScroll restores scrollTop to 352 so the collapsed header stays in view.
  boxClientHeight = 224;
  boxScrollHeight = 576;
  headerAbsTop = 552;
  stepHeight = 24;
  box.scrollTop = 98;
  await act(async () => {
    button.dispatchEvent(new dom!.window.CustomEvent(ANCHORED_COLLAPSE_EVENT, { bubbles: true, detail: false }));
    setOpen(false);
  });
  expect(box.hasAttribute("data-has-open-child")).toBe(false);
  expect(box.scrollTop).toBe(352);
});
