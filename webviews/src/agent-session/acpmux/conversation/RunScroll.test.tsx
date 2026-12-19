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

test("expanding inner steps adds only their rendered body height, holds through close exit fade, and restores 224px once closed", async () => {
  let setState!: (state: { first: "closed" | "open" | "fading"; second: boolean }) => void;
  function StepFixture() {
    const [state, update] = useState<{ first: "closed" | "open" | "fading"; second: boolean }>({
      first: "closed",
      second: false,
    });
    setState = update;
    return (
      <>
        <div className="cv-step">
          <button type="button" className="cv-tool is-toggle" aria-expanded={state.first === "open"}>
            Run command 1
          </button>
          {state.first !== "closed" && (
            <div
              className="cv-fold cv-anchored-collapse"
              data-open={state.first === "open" ? "true" : "false"}
              ref={(el) => {
                if (el) el.getBoundingClientRect = () => rect(0, 82);
              }}
            >
              <pre>output 1</pre>
            </div>
          )}
          <button type="button" aria-haspopup="menu" aria-expanded="true">
            Menu
          </button>
        </div>
        <div className="cv-step">
          <button type="button" className="cv-tool is-toggle" aria-expanded={state.second}>
            Run command 2
          </button>
          {state.second && (
            <div
              className="cv-fold cv-anchored-collapse"
              data-open="true"
              ref={(el) => {
                if (el) el.getBoundingClientRect = () => rect(0, 82);
              }}
            >
              <pre>output 2</pre>
            </div>
          )}
        </div>
      </>
    );
  }
  const container = await render(<StepFixture />);
  const box = container.querySelector<HTMLElement>(".cv-run-scroll")!;
  // Collapsed run stays capped at 224px even when an unrelated menu trigger has aria-haspopup.
  expect(box.hasAttribute("data-has-open-child")).toBe(false);
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("");

  // Expanding one 82px body adds exactly 82px to the cap (not jumping to 560px).
  await act(async () => setState({ first: "open", second: false }));
  expect(box.hasAttribute("data-has-open-child")).toBe(true);
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("82px");

  // Expanding a second 82px body sums both expanded bodies (164px).
  await act(async () => setState({ first: "open", second: true }));
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("164px");

  // Closing the second returns extra to 82px; during the first's 40ms close exit-lead fade
  // (aria-expanded=false, .cv-anchored-collapse still mounted), the 82px extra holds steady.
  await act(async () => setState({ first: "fading", second: false }));
  expect(box.hasAttribute("data-has-open-child")).toBe(true);
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("82px");

  // Once the body unmounts, data-has-open-child and --cv-run-scroll-open-extra clear in one frame.
  await act(async () => setState({ first: "closed", second: false }));
  expect(box.hasAttribute("data-has-open-child")).toBe(false);
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("");

  // Verify conversation.css applies per-expansion delta height clamped to 75vh with no transition.
  const css = readFileSync(new URL("./conversation.css", import.meta.url), "utf8");
  const rule = css.match(/\.cv-run-scroll\[data-has-open-child\][^}]*\}/)?.[0] ?? "";
  expect(rule).toContain("min(calc(var(--grid-base) * 56 + var(--cv-run-scroll-open-extra, 0px)), 75vh)");
  expect(rule).not.toMatch(/transition/i);
});

test("expanding a bottom step preserves scrollTop when its body fits the delta cap, and scrolls down minimally when exceeding 75vh", async () => {
  let setBodyHeight!: (height: number | null) => void;
  function BottomStepFixture() {
    const [bodyHeight, update] = useState<number | null>(null);
    setBodyHeight = update;
    return (
      <div className="cv-step" data-testid="bottom-step">
        <button type="button" className="cv-tool is-toggle" aria-expanded={bodyHeight !== null}>
          Bottom tool call
        </button>
        {bodyHeight !== null && (
          <div
            className="cv-fold cv-anchored-collapse"
            data-open="true"
            ref={(el) => {
              if (el) el.getBoundingClientRect = () => rect(0, bodyHeight);
            }}
          >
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

  // 800px viewport -> 75vh ceiling = 600px.
  Object.defineProperty(dom!.window, "innerHeight", { configurable: true, value: 800 });

  // Scenario A: 18-row run scrolled to bottom (scrollTop=352 over 576px, 224px box).
  // Expanding an 82px body raises cap to 306px over 658px -> scrollTop stays 352 (0 rows above flood in).
  let boxClientHeight = 224;
  let boxScrollHeight = 658;
  let headerAbsTop = 552;
  let stepHeight = 106; // 24px header + 82px body
  Object.defineProperty(box, "clientHeight", { configurable: true, get: () => boxClientHeight });
  Object.defineProperty(box, "scrollHeight", { configurable: true, get: () => boxScrollHeight });
  box.scrollTop = 352;
  box.getBoundingClientRect = () => rect(0, boxClientHeight);
  button.getBoundingClientRect = () => rect(headerAbsTop - box.scrollTop, 24);
  step.getBoundingClientRect = () => rect(headerAbsTop - box.scrollTop, stepHeight);

  await act(async () => {
    button.dispatchEvent(new dom!.window.CustomEvent(ANCHORED_COLLAPSE_EVENT, { bubbles: true, detail: true }));
    setBodyHeight(82);
  });
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("82px");
  expect(box.scrollTop).toBe(352);

  // Scenario B: huge 500px body exceeds 75vh (600px ceiling: 224 + 500 = 724 -> clamped to 600px).
  // Scroll down minimally from 352 -> 476 (1076 - 600) so the full 500px body fits without revealing rows above.
  await act(async () => setBodyHeight(null));
  boxClientHeight = 224;
  boxScrollHeight = 1076; // 576 + 500
  headerAbsTop = 552;
  stepHeight = 524; // 24px header + 500px body
  box.scrollTop = 352;
  await act(async () => {
    button.dispatchEvent(new dom!.window.CustomEvent(ANCHORED_COLLAPSE_EVENT, { bubbles: true, detail: true }));
    setBodyHeight(500);
  });
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("500px");
  expect(box.scrollTop).toBe(476);

  // Scenario C: collapsing back to 224px clears the extra height and keeps the collapsed header in view.
  boxClientHeight = 224;
  boxScrollHeight = 576;
  headerAbsTop = 552;
  stepHeight = 24;
  box.scrollTop = 270;
  await act(async () => {
    button.dispatchEvent(new dom!.window.CustomEvent(ANCHORED_COLLAPSE_EVENT, { bubbles: true, detail: false }));
    setBodyHeight(null);
  });
  expect(box.hasAttribute("data-has-open-child")).toBe(false);
  expect(box.style.getPropertyValue("--cv-run-scroll-open-extra")).toBe("");
  expect(box.scrollTop).toBe(352);
});
