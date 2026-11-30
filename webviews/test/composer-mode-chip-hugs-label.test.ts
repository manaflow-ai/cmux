// l10n-allow-file: test fixtures.
// The mode chip hugs its label, its chevron right after it (cmux#68790: "Auto      ⌄", the label held
// the room of the longest mode as a blank gap), while the controls row still counts that room when it
// picks its forms, so a mode pick never shortens or moves the model chip (cmux#53226).
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "./support/importWithDom";

const { rowStep } = await importWithDom(() => import("../src/agent-session/acpmux/composerRowFit"));
const { shortModelName } = await importWithDom(() => import("../src/agent-session/acpmux/composerPickerModel"));

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "HTMLElement", "Element", "getComputedStyle"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><body></body>");
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  });
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

function sized<T extends HTMLElement>(element: T, width: number): T {
  element.getBoundingClientRect = () =>
    ({ width, height: 20, top: 0, left: 0, right: width, bottom: 20, x: 0, y: 0, toJSON() {} }) as DOMRect;
  return element;
}

/** The plain quiet row (its room alone decides its forms): the mode chip showing "Auto" (30 px of a
 *  70 px chip) whose longest mode takes 120 px, and a 150 px model chip. */
function quietRow(roomWidth: number, withRoom: boolean): HTMLElement {
  const document = dom.window.document;
  const bar = document.createElement("div");
  bar.className = "acpmux-composer-bar acpmux-composer-foot";
  bar.dataset.footerLook = "plain";
  Object.defineProperty(bar, "clientWidth", { value: roomWidth });
  const access = sized(document.createElement("span"), 70);
  access.className = "acpmux-mode acpmux-access";
  const button = document.createElement("button");
  const label = sized(document.createElement("span"), 30);
  label.className = "acpmux-mode-text";
  label.dataset.fitPart = "access";
  label.dataset.fitForms = "full";
  label.append("Auto");
  if (withRoom) {
    const room = sized(document.createElement("span"), 120);
    room.className = "acpmux-mode-room";
    room.dataset.label = "Bypass permissions";
    label.append(room);
  }
  button.append(label);
  access.append(button);
  const model = sized(document.createElement("span"), 150);
  model.className = "acpmux-model";
  bar.append(access, model);
  document.body.append(bar);
  return bar;
}

describe("the mode chip hugs its label (cmux#68790)", () => {
  test("the row keeps the longest mode's room though the chip draws only its own label", () => {
    // 70 + 150 fits 230 px; with the longest mode (90 px more) it does not, so the row takes a step
    // now, as it would with "Bypass permissions" picked: a pick never changes the row's forms.
    expect(rowStep(quietRow(230, false))).toBe(0);
    expect(rowStep(quietRow(230, true))).toBeGreaterThan(0);
    // With room for the longest mode, nothing steps.
    expect(rowStep(quietRow(320, true))).toBe(0);
  });

  test("the model keeps its vendor when dropping it would leave a version alone", () => {
    expect(shortModelName("Gemini 4 Neon", undefined, "Gemini CLI")).toBeUndefined();
    expect(shortModelName("Gemini 4 Neon", "4 Neon", "Gemini CLI")).toBeUndefined();
    expect(shortModelName("Grok 4", undefined, "Grok")).toBeUndefined();
    expect(shortModelName("Claude Opus 5.5", undefined, "Claude Code")).toBe("Opus 5.5");
    expect(shortModelName("Claude Opus 5.5", "Opus 5.5")).toBe("Opus 5.5");
  });
});
